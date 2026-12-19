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

public enum LibraryRepositoryError: Error, Sendable, Equatable, LocalizedError {
    /// The target belongs to a household co-member. Co-members' libraries are
    /// read-only here: RLS rejects the push, and a permanently-failing entry at
    /// the head of the FIFO outbox would block every later push.
    case readOnlyHouseholdContent
    /// The recipe is a progressive-snapshot card whose body hasn't loaded yet.
    case recipeBodyNotLoaded

    public var errorDescription: String? {
        switch self {
        case .readOnlyHouseholdContent: "This recipe belongs to a household member and can't be changed."
        case .recipeBodyNotLoaded: "This recipe is still downloading. Try again once sync finishes."
        }
    }
}

/// Everything the recipe detail screen needs to decide what is editable.
public struct RecipeDetail: Sendable {
    public let recipe: Recipe
    public let collectionId: String
    /// The recipe's collection is a co-member's (read-only) household-shared collection.
    public let isHouseholdShared: Bool
    /// `false` while the progressive snapshot's bodies stage is still outstanding.
    public let isBodyLoaded: Bool
}

/// Scopes of server-mirrored rows that can be reconciled against the server's id set
/// to drop rows deleted elsewhere (pulls are `updated_at`-keyset and never see deletes).
public enum ReconcileScope: Sendable, Hashable {
    case ownCollections(ownerId: String)
    case ownRecipes(ownerId: String)
    case ownRecipeTags(ownerId: String)
    case ownCookingEvents(ownerId: String)
    case ownCollectionNotes(ownerId: String)
    case ownConversionRules(ownerId: String)
    case ownMulticookSessions(ownerId: String)
    case householdCollections(householdId: String)
    case householdRecipes(householdId: String)
    case householdRecipeTags(householdId: String)
    case householdCookingEvents(householdId: String)
    case householdCollectionNotes(householdId: String)
    case householdMulticookSessions(householdId: String)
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

    var writer: any DatabaseWriter { database.writer }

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
            try Self.assertCollectionWritable(db, collectionId: record.id)
            try record.save(db)
            try Self.enqueueOutbox(db, kind: .collectionSave, entityId: record.id, collectionId: nil, now: now)
        }
    }

    /// Soft-deletes a collection + its recipes locally and enqueues `collection_delete`.
    public func deleteCollection(id: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            try Self.assertCollectionWritable(db, collectionId: id)
            try db.execute(
                sql: "UPDATE recipe_collections SET deleted = 1, updated_at = ? WHERE id = ?",
                arguments: [now, id]
            )
            let recipeIds = try String.fetchAll(
                db, sql: "SELECT id FROM recipes WHERE collection_id = ?", arguments: [id]
            )
            try Self.deleteRecipeDependents(db, ids: recipeIds, evictingHousehold: false)
            try db.execute(sql: "DELETE FROM collection_notes WHERE collection_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM outbox WHERE kind = 'collection_note_save' AND collection_id = ?", arguments: [id])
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

    public func fetchRecipeDetail(id: String) throws -> RecipeDetail? {
        try writer.read { db in
            guard let rec = try RecipeRecord.fetchOne(
                db,
                sql: "SELECT * FROM recipes WHERE id = ? AND deleted = 0",
                arguments: [id]
            ) else { return nil }
            let shared = try Self.isHouseholdCollection(db, collectionId: rec.collectionId)
            return RecipeDetail(
                recipe: rec.toDomain(),
                collectionId: rec.collectionId,
                isHouseholdShared: shared,
                isBodyLoaded: rec.isBodyLoaded
            )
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
            try Self.assertCollectionWritable(db, collectionId: collectionId)
            let existing = try RecipeRecord.fetchOne(db, key: recipe.id)
            if let existing {
                try Self.assertCollectionWritable(db, collectionId: existing.collectionId)
                // Editing a card whose body hasn't arrived would push `[]` for the
                // ingredients/instructions and wipe them server-side.
                if !existing.deleted && !existing.isBodyLoaded {
                    throw LibraryRepositoryError.recipeBodyNotLoaded
                }
            }
            let order: Int
            if let sortOrder {
                order = sortOrder
            } else if let existing, !existing.deleted, existing.collectionId == collectionId {
                order = existing.sortOrder
            } else {
                let maxOrder = try Int.fetchOne(
                    db, sql: "SELECT COALESCE(MAX(sort_order), -1) FROM recipes WHERE collection_id = ? AND deleted = 0",
                    arguments: [collectionId]
                ) ?? -1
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
            try Self.assertCollectionWritable(db, collectionId: rec.collectionId)
            rec.starred.toggle()
            rec.updatedAt = now
            try rec.update(db)
            try Self.enqueueOutbox(
                db, kind: .recipeSave, entityId: rec.id, collectionId: rec.collectionId, now: now, recipeStarred: rec.starred
            )
            return rec.starred
        }
    }

    public func reorderRecipes(collectionId: String, orderedRecipeIds: [String]) throws {
        let now = Self.nowMs()
        try writer.write { db in
            try Self.assertCollectionWritable(db, collectionId: collectionId)
            for (index, recipeId) in orderedRecipeIds.enumerated() {
                try db.execute(
                    sql: "UPDATE recipes SET sort_order = ?, updated_at = ? WHERE id = ? AND collection_id = ? AND deleted = 0",
                    arguments: [index, now, recipeId, collectionId]
                )
                if db.changesCount > 0 {
                    try Self.enqueueOutbox(db, kind: .recipeReorder, entityId: recipeId, collectionId: collectionId, now: now)
                }
            }
        }
    }

    public func deleteRecipe(id: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            let collectionId = try String.fetchOne(db, sql: "SELECT collection_id FROM recipes WHERE id = ?", arguments: [id])
            if let collectionId { try Self.assertCollectionWritable(db, collectionId: collectionId) }
            try db.execute(
                sql: "UPDATE recipes SET deleted = 1, updated_at = ? WHERE id = ?",
                arguments: [now, id]
            )
            try Self.deleteRecipeDependents(db, ids: [id], evictingHousehold: false)
            try Self.enqueueOutbox(db, kind: .recipeDelete, entityId: id, collectionId: collectionId, now: now)
        }
    }

    // MARK: - High-Throughput Sync Batch Upserts (No Outbox Enqueue)

    /// Bulk-upsert pulled collections in a single WAL transaction.
    ///
    /// Postgres is canonical, so a pulled row always wins — *unless* the row has an
    /// unpushed local edit in the outbox. We deliberately don't compare `updated_at`:
    /// local stamps come from the device clock while pulled ones are server time, so
    /// a fast device clock would silently discard newer server versions.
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
                WHERE recipe_collections.deleted = 0 AND NOT EXISTS (
                    SELECT 1 FROM outbox o
                    WHERE o.entity_id = excluded.id
                      AND o.kind IN ('collection_save', 'collection_delete')
                )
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

    /// Upsert pulled recipe rows (Stage 1 cards, or full keyset rows), preserving any
    /// existing body when the incoming row has none. Rows with unpushed local edits
    /// are skipped (see `upsertCollectionsBatch` for why this isn't an `updated_at` compare).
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
                ) SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
                WHERE NOT EXISTS (SELECT 1 FROM recipe_collections WHERE id = ? AND deleted = 1)
                ON CONFLICT(id) DO UPDATE SET
                    collection_id = excluded.collection_id,
                    title = excluded.title,
                    servings_amount = excluded.servings_amount,
                    servings_description = excluded.servings_description,
                    servings_amount_max = excluded.servings_amount_max,
                    sort_order = CASE WHEN EXISTS (
                        SELECT 1 FROM outbox WHERE entity_id = excluded.id AND kind = 'recipe_reorder'
                    ) THEN recipes.sort_order ELSE excluded.sort_order END,
                    notes = excluded.notes,
                    parent_recipe_id = excluded.parent_recipe_id,
                    description = excluded.description,
                    time_estimate = excluded.time_estimate,
                    equipment = excluded.equipment,
                    book_title = excluded.book_title,
                    page_numbers = excluded.page_numbers,
                    source_image_text = excluded.source_image_text,
                    source_url = excluded.source_url,
                    starred = CASE WHEN EXISTS (
                        SELECT 1 FROM outbox WHERE entity_id = excluded.id AND kind = 'recipe_save' AND recipe_starred IS NOT NULL
                    ) THEN recipes.starred ELSE excluded.starred END,
                    cover_image_path = excluded.cover_image_path,
                    has_content = excluded.has_content,
                    ingredients = COALESCE(excluded.ingredients, recipes.ingredients),
                    instructions = COALESCE(excluded.instructions, recipes.instructions),
                    ingredients_text = CASE WHEN excluded.ingredients IS NOT NULL THEN excluded.ingredients_text ELSE recipes.ingredients_text END,
                    updated_at = excluded.updated_at,
                    deleted = excluded.deleted
                WHERE recipes.deleted = 0 AND \(Self.recipeGraphNotPendingSQL(idExpr: "excluded.id"))
                """)
            // A pending local edit (e.g. a star toggle) on a card whose body hasn't
            // loaded still needs the body filled in, or it could never be edited/pushed.
            let fillBody = try db.makeStatement(sql: """
                UPDATE recipes
                SET ingredients = ?, instructions = ?, ingredients_text = ?, has_content = ?
                WHERE id = ? AND deleted = 0 AND (ingredients IS NULL OR instructions IS NULL)
                """)
            for r in records {
                try stmt.execute(arguments: [
                    r.id, r.collectionId, r.title, r.servingsAmount, r.servingsDescription, r.servingsAmountMax,
                    r.sortOrder, r.notes, r.parentRecipeId, r.description, r.timeEstimate, r.equipment,
                    r.bookTitle, r.pageNumbers, r.sourceImageText, r.sourceUrl, r.starred,
                    r.coverImagePath, r.hasContent, r.ingredients, r.instructions, r.ingredientsText,
                    r.updatedAt, r.deleted, r.collectionId,
                ])
                applied += db.changesCount
                if let ing = r.ingredients, let inst = r.instructions {
                    try fillBody.execute(arguments: [ing, inst, r.ingredientsText, r.hasContent, r.id])
                }
            }
            return applied
        }
    }

    /// Stage 2 of progressive snapshot load: attach folded JSONB bodies + recompute `ingredients_text` & FTS5.
    /// Never overwrites a body the user edited locally between the two stages (pending outbox entry).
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
                WHERE id = ? AND deleted = 0
                  AND (
                    ingredients IS NULL OR instructions IS NULL
                    OR \(Self.recipeGraphNotPendingSQL(idExpr: "recipes.id"))
                  )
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
                let pattern = "%\(Self.escapeLike(trimmed.lowercased()))%"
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
                          AND (
                            swiftLowercaseString(r.title) LIKE ? ESCAPE '\\'
                            OR r.ingredients_text LIKE ? ESCAPE '\\'
                          )
                        ORDER BY
                            CASE WHEN swiftLowercaseString(r.title) LIKE ? ESCAPE '\\' THEN 0 ELSE 1 END,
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
                WHERE NOT EXISTS (
                    SELECT 1 FROM outbox o
                    WHERE o.kind = 'embedding_push' AND o.entity_id = excluded.recipe_id
                )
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
            try Self.assertNotHouseholdRow(db, table: "cooking_events", id: rec.id)
            try rec.save(db)
            try Self.enqueueOutbox(db, kind: .cookingEventSave, entityId: rec.id, collectionId: nil, now: now)
        }
    }

    public func deleteCookingEvent(id: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            try Self.assertNotHouseholdRow(db, table: "cooking_events", id: id)
            try db.execute(sql: "DELETE FROM cooking_events WHERE id = ?", arguments: [id])
            try Self.enqueueOutbox(db, kind: .cookingEventDelete, entityId: id, collectionId: nil, now: now)
        }
    }

    // MARK: - Multicook Sessions

    public func listMulticookSessions(ownerId: String) throws -> [MulticookSession] {
        try writer.read { db in
            try MulticookSessionRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM multicook_sessions
                    WHERE deleted = 0
                      AND (owner_id = ? OR shared_with_household_id IS NOT NULL)
                    ORDER BY
                      CASE status WHEN 'ACTIVE' THEN 0 WHEN 'PLANNED' THEN 1 ELSE 2 END ASC,
                      updated_at DESC
                    """,
                arguments: [ownerId]
            ).map { $0.toDomain() }
        }
    }

    public func fetchMulticookSession(id: String) throws -> MulticookSession? {
        try writer.read { db in
            try MulticookSessionRecord.fetchOne(
                db,
                sql: "SELECT * FROM multicook_sessions WHERE id = ? AND deleted = 0",
                arguments: [id]
            )?.toDomain()
        }
    }

    public func findMulticookSession(ownerId: String, plannedDate: String, mealSlot: MealSlot? = nil) throws -> MulticookSession? {
        try writer.read { db in
            if let mealSlot {
                return try MulticookSessionRecord.fetchOne(
                    db,
                    sql: """
                        SELECT * FROM multicook_sessions
                        WHERE deleted = 0 AND owner_id = ? AND planned_date = ? AND meal_slot = ?
                        ORDER BY updated_at DESC LIMIT 1
                        """,
                    arguments: [ownerId, plannedDate, mealSlot.rawValue]
                )?.toDomain()
            }
            return try MulticookSessionRecord.fetchOne(
                db,
                sql: """
                    SELECT * FROM multicook_sessions
                    WHERE deleted = 0 AND owner_id = ? AND planned_date = ? AND meal_slot IS NULL
                    ORDER BY updated_at DESC LIMIT 1
                    """,
                arguments: [ownerId, plannedDate]
            )?.toDomain()
        }
    }

    public func saveMulticookSession(_ session: MulticookSession, ownerId: String) throws {
        let now = Self.nowMs()
        let rec = MulticookSessionRecord(domain: session, ownerId: ownerId, updatedAt: now)
        try writer.write { db in
            try Self.assertNotHouseholdRow(db, table: "multicook_sessions", id: rec.id)
            try rec.save(db)
            try Self.enqueueOutbox(db, kind: .multicookSessionSave, entityId: rec.id, collectionId: nil, now: now)
        }
    }

    public func deleteMulticookSession(id: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            try Self.assertNotHouseholdRow(db, table: "multicook_sessions", id: id)
            try db.execute(sql: "DELETE FROM multicook_sessions WHERE id = ?", arguments: [id])
            try Self.enqueueOutbox(db, kind: .multicookSessionDelete, entityId: id, collectionId: nil, now: now)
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
            try Self.assertNotHouseholdRow(db, table: "recipe_tags", id: id)
            try db.execute(sql: "DELETE FROM recipe_tags WHERE id = ?", arguments: [id])
            try Self.enqueueOutbox(db, kind: .recipeTagDelete, entityId: id, collectionId: nil, now: now)
        }
    }

    /// A different device may have already created this tag with its own ID.
    /// Redirect a delete queued during the push to that canonical server row.
    public func adoptServerTagId(localId: String, serverId: String) throws {
        guard localId != serverId else { return }
        try writer.write { db in
            if var tag = try RecipeTagRecord.fetchOne(db, key: localId) {
                _ = try tag.delete(db)
                tag.id = serverId
                try tag.save(db)
            }
            let deleteKind = OutboxKind.recipeTagDelete.rawValue
            try db.execute(sql: """
                INSERT INTO local_delete_tombstones (entity_id, kind, deleted_at)
                SELECT ?, kind, deleted_at FROM local_delete_tombstones WHERE entity_id = ? AND kind = ?
                ON CONFLICT(entity_id, kind) DO UPDATE SET deleted_at = MAX(deleted_at, excluded.deleted_at)
                """, arguments: [serverId, localId, deleteKind])
            try db.execute(
                sql: "DELETE FROM local_delete_tombstones WHERE entity_id = ? AND kind = ?",
                arguments: [localId, deleteKind]
            )
            try db.execute(
                sql: "UPDATE outbox SET entity_id = ? WHERE entity_id = ? AND kind IN ('recipe_tag_save', 'recipe_tag_delete')",
                arguments: [serverId, localId]
            )
        }
    }

    public func listAllTagsWithCounts(ownerId: String) throws -> [(label: String, count: Int)] {
        try writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT t.label, COUNT(DISTINCT t.recipe_id) AS cnt
                    FROM recipe_tags t JOIN recipes r ON r.id = t.recipe_id
                    WHERE t.deleted = 0 AND r.deleted = 0 AND (t.owner_id = ? OR t.shared_with_household_id IS NOT NULL)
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
            try Self.assertNotHouseholdRow(db, table: "collection_notes", id: rec.id)
            if let collectionId = rec.collectionId { try Self.assertCollectionWritable(db, collectionId: collectionId) }
            try rec.save(db)
            try Self.enqueueOutbox(db, kind: .collectionNoteSave, entityId: rec.id, collectionId: rec.collectionId, now: now)
        }
    }

    public func deleteCollectionNote(id: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            try Self.assertNotHouseholdRow(db, table: "collection_notes", id: id)
            try db.execute(sql: "DELETE FROM collection_notes WHERE id = ?", arguments: [id])
            try Self.enqueueOutbox(db, kind: .collectionNoteDelete, entityId: id, collectionId: nil, now: now)
        }
    }

    public func listHouseConversionRules(ownerId: String) throws -> [ConversionRule] {
        try writer.read { db in
            try ConversionRuleRecord.fetchAll(
                db,
                sql: "SELECT * FROM conversion_rules WHERE owner_id = ? AND recipe_id IS NULL AND deleted = 0 ORDER BY ingredient_name ASC, from_unit ASC",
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
            try Self.deleteHouseholdWatermarks(db, ownerId: ownerId)
        }
    }

    /// Sharing changes can make existing rows visible without bumping their timestamps.
    public func updateHouseholdSharingScope(ownerId: String, householdId: String?, sharingOwnerIds: [String]) throws {
        let topic = "household_members:\(ownerId)"
        let scope = SyncStateRecord(
            topic: topic, highWaterTs: householdId ?? "", highWaterId: sharingOwnerIds.sorted().joined(separator: ",")
        )
        try writer.write { db in
            let previous = try SyncStateRecord.fetchOne(db, key: topic)
            guard previous?.highWaterTs != scope.highWaterTs || previous?.highWaterId != scope.highWaterId else { return }
            try Self.deleteHouseholdWatermarks(db, ownerId: ownerId)
            try scope.save(db)
        }
    }

    private static func deleteHouseholdWatermarks(_ db: Database, ownerId: String) throws {
        try db.execute(
            sql: #"DELETE FROM sync_state WHERE topic LIKE ? ESCAPE '\'"#,
            arguments: ["household\\_%:\(escapeLike(ownerId)):%"]
        )
    }

    public func pendingRecipeStarred(outboxId: Int64) throws -> Bool? {
        try writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT recipe_starred FROM outbox WHERE id = ?", arguments: [outboxId])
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
            for start in stride(from: 0, to: ids.count, by: 400) {
                let slice = Array(ids[start..<min(start + 400, ids.count)])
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

    // MARK: - Pulled Tail Topics (tags, cooking events, notes, conversion rules)

    /// Apply pulled rows for a hard-delete table, skipping rows with an unpushed local
    /// save/delete or a local delete tombstone (so a stale pull can't resurrect them).
    private func applyPulled<R: PersistableRecord & Sendable>(
        _ records: [R],
        id: (R) -> String,
        saveKind: OutboxKind,
        deleteKind: OutboxKind,
        shouldApply: (Database, R) throws -> Bool = { _, _ in true }
    ) throws -> Int {
        guard !records.isEmpty else { return 0 }
        let ids = records.map(id)
        return try writer.write { db in
            let blocked = try Self.blockedIds(db, ids: ids, saveKind: saveKind, deleteKind: deleteKind)
            var applied = 0
            for r in records where !blocked.contains(id(r)) {
                guard try shouldApply(db, r) else { continue }
                try r.save(db)
                applied += 1
            }
            return applied
        }
    }

    @discardableResult
    public func applyPulledRecipeTags(_ records: [RecipeTagRecord]) throws -> Int {
        try applyPulled(records, id: \.id, saveKind: .recipeTagSave, deleteKind: .recipeTagDelete) { db, tag in
            let duplicateIds = try String.fetchAll(
                db,
                sql: "SELECT id FROM recipe_tags WHERE owner_id = ? AND recipe_id = ? AND label = ? AND id <> ?",
                arguments: [tag.ownerId, tag.recipeId, tag.label, tag.id]
            )
            guard try Self.blockedIds(db, ids: duplicateIds, saveKind: .recipeTagSave, deleteKind: .recipeTagDelete).isEmpty else {
                return false
            }
            try Self.deleteIds(db, table: "recipe_tags", ids: duplicateIds)
            return true
        }
    }

    @discardableResult
    public func applyPulledCookingEvents(_ records: [CookingEventRecord]) throws -> Int {
        try applyPulled(records, id: \.id, saveKind: .cookingEventSave, deleteKind: .cookingEventDelete)
    }

    @discardableResult
    public func applyPulledMulticookSessions(_ records: [MulticookSessionRecord]) throws -> Int {
        try applyPulled(records, id: \.id, saveKind: .multicookSessionSave, deleteKind: .multicookSessionDelete)
    }

    @discardableResult
    public func applyPulledCollectionNotes(_ records: [CollectionNoteRecord]) throws -> Int {
        try applyPulled(records, id: \.id, saveKind: .collectionNoteSave, deleteKind: .collectionNoteDelete) { db, note in
            guard let collectionId = note.collectionId else { return true }
            return try Bool.fetchOne(
                db, sql: "SELECT deleted FROM recipe_collections WHERE id = ?", arguments: [collectionId]
            ) != true
        }
    }

    @discardableResult
    public func applyPulledConversionRules(_ records: [ConversionRuleRecord]) throws -> Int {
        try applyPulled(records, id: \.id, saveKind: .conversionRuleSave, deleteKind: .conversionRuleDelete)
    }

    private static func blockedIds(_ db: Database, ids: [String], saveKind: OutboxKind, deleteKind: OutboxKind) throws -> Set<String> {
        var result: Set<String> = []
        for start in stride(from: 0, to: ids.count, by: 400) {
            let slice = Array(ids[start..<min(start + 400, ids.count)])
            let ph = Array(repeating: "?", count: slice.count).joined(separator: ",")
            var args: [any DatabaseValueConvertible] = [saveKind.rawValue, deleteKind.rawValue]
            args.append(contentsOf: slice)
            args.append(deleteKind.rawValue)
            args.append(contentsOf: slice)
            let rows = try String.fetchAll(
                db,
                sql: """
                    SELECT entity_id FROM outbox WHERE kind IN (?, ?) AND entity_id IN (\(ph))
                    UNION
                    SELECT entity_id FROM local_delete_tombstones WHERE kind = ? AND entity_id IN (\(ph))
                    """,
                arguments: StatementArguments(args)
            )
            result.formUnion(rows)
        }
        return result
    }

    // MARK: - Household Cache Eviction

    /// Drop cached household content the viewer can no longer read (left/switched
    /// households, or a co-member stopped sharing). Keeps only marked rows that belong
    /// to `householdId` AND to a member currently sharing into it; `nil` drops them all.
    /// Local-only cache eviction — never enqueues a server delete. Mirrors the web's
    /// `purgeUnreadableHouseholdContent`. Returns the number of collections purged.
    @discardableResult
    public func purgeUnreadableHouseholdContent(householdId: String?, sharingOwnerIds: [String]) throws -> Int {
        var keepSql = ""
        var keepArgs: [any DatabaseValueConvertible] = []
        if let householdId, !sharingOwnerIds.isEmpty {
            let ph = Array(repeating: "?", count: sharingOwnerIds.count).joined(separator: ",")
            keepSql = " AND NOT (shared_with_household_id = ? AND owner_id IN (\(ph)))"
            keepArgs.append(householdId)
            keepArgs.append(contentsOf: sharingOwnerIds)
        }
        let whereSql = "shared_with_household_id IS NOT NULL\(keepSql)"
        return try writer.write { db in
            let staleCollections = try String.fetchAll(
                db,
                sql: "SELECT id FROM recipe_collections WHERE \(whereSql)",
                arguments: StatementArguments(keepArgs)
            )
            try Self.hardDeleteRecipes(db, inCollections: staleCollections, evictingHousehold: true)
            var removed = 0
            for table in ["recipe_collections", "cooking_events", "recipe_tags", "collection_notes", "multicook_sessions"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE \(whereSql)", arguments: StatementArguments(keepArgs))
                removed += db.changesCount
            }
            return removed
        }
    }

    // MARK: - Delete Reconciliation

    /// Number of locally-mirrored, non-deleted rows in `scope`.
    public func countLocalRows(_ scope: ReconcileScope) throws -> Int {
        let q = Self.reconcileQuery(scope)
        return try writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM (\(q.idsSql))", arguments: q.args) ?? 0
        }
    }

    /// Hard-deletes local rows in `scope` that are absent from `serverIds` and have no
    /// unpushed local edit. Local-only (no outbox): the server already deleted them.
    /// Returns the number of rows removed.
    @discardableResult
    public func removeRowsMissingOnServer(_ scope: ReconcileScope, serverIds: Set<String>) throws -> Int {
        let q = Self.reconcileQuery(scope)
        return try writer.write { db in
            let localIds = try String.fetchAll(db, sql: q.idsSql, arguments: q.args)
            let missing = localIds.filter { !serverIds.contains($0) }
            guard !missing.isEmpty else { return 0 }
            var pending = Set<String>()
            if !q.pendingKinds.isEmpty {
                let placeholders = q.pendingKinds.map { _ in "?" }.joined(separator: ",")
                pending = try Set(String.fetchAll(
                    db, sql: "SELECT entity_id FROM outbox WHERE kind IN (\(placeholders))",
                    arguments: StatementArguments(q.pendingKinds.map(\.rawValue))
                ))
            }
            if case .ownCollections = scope {
                pending.formUnion(try String.fetchAll(db, sql: """
                    SELECT collection_id FROM outbox
                    WHERE collection_id IS NOT NULL AND kind IN ('recipe_save', 'recipe_reorder', 'collection_note_save')
                    """))
            }
            let zombies = missing.filter { !pending.contains($0) }
            guard !zombies.isEmpty else { return 0 }
            switch q.table {
            case "recipe_collections":
                let evictingHousehold: Bool
                if case .householdCollections = scope { evictingHousehold = true } else { evictingHousehold = false }
                try Self.hardDeleteRecipes(db, inCollections: zombies, evictingHousehold: evictingHousehold)
                try Self.deleteCollectionNotes(db, collectionIds: zombies)
                try Self.deleteIds(db, table: "recipe_collections", ids: zombies)
            case "recipes":
                let evictingHousehold: Bool
                if case .householdRecipes = scope { evictingHousehold = true } else { evictingHousehold = false }
                try Self.hardDeleteRecipes(db, ids: zombies, evictingHousehold: evictingHousehold)
            default:
                try Self.deleteIds(db, table: q.table, ids: zombies)
            }
            return zombies.count
        }
    }

    private struct ReconcileQuery {
        let table: String
        let idsSql: String
        let args: StatementArguments
        let pendingKinds: [OutboxKind]
    }

    private static func reconcileQuery(_ scope: ReconcileScope) -> ReconcileQuery {
        let ownCollections = "SELECT id FROM recipe_collections WHERE owner_id = ? AND shared_with_household_id IS NULL"
        let hhCollections = "SELECT id FROM recipe_collections WHERE shared_with_household_id = ?"
        switch scope {
        case .ownCollections(let ownerId):
            return ReconcileQuery(
                table: "recipe_collections",
                idsSql: "\(ownCollections) AND deleted = 0",
                args: [ownerId],
                pendingKinds: [.collectionSave, .collectionDelete]
            )
        case .householdCollections(let householdId):
            return ReconcileQuery(
                table: "recipe_collections",
                idsSql: "\(hhCollections) AND deleted = 0",
                args: [householdId],
                pendingKinds: [.collectionSave, .collectionDelete]
            )
        case .ownRecipes(let ownerId):
            return ReconcileQuery(
                table: "recipes",
                idsSql: "SELECT id FROM recipes WHERE deleted = 0 AND collection_id IN (\(ownCollections))",
                args: [ownerId],
                pendingKinds: [.recipeSave, .recipeDelete, .recipeReorder]
            )
        case .householdRecipes(let householdId):
            return ReconcileQuery(
                table: "recipes",
                idsSql: "SELECT id FROM recipes WHERE deleted = 0 AND collection_id IN (\(hhCollections))",
                args: [householdId],
                pendingKinds: [.recipeSave, .recipeDelete, .recipeReorder]
            )
        case .ownRecipeTags(let ownerId):
            return ownTable("recipe_tags", ownerId, [.recipeTagSave, .recipeTagDelete])
        case .ownCookingEvents(let ownerId):
            return ownTable("cooking_events", ownerId, [.cookingEventSave, .cookingEventDelete])
        case .ownCollectionNotes(let ownerId):
            return ownTable("collection_notes", ownerId, [.collectionNoteSave, .collectionNoteDelete])
        case .ownConversionRules(let ownerId):
            return ReconcileQuery(
                table: "conversion_rules",
                idsSql: "SELECT id FROM conversion_rules WHERE owner_id = ? AND deleted = 0",
                args: [ownerId],
                pendingKinds: [.conversionRuleSave, .conversionRuleDelete]
            )
        case .ownMulticookSessions(let ownerId):
            return ownTable("multicook_sessions", ownerId, [.multicookSessionSave, .multicookSessionDelete])
        case .householdRecipeTags(let householdId):
            return householdTable("recipe_tags", householdId)
        case .householdCookingEvents(let householdId):
            return householdTable("cooking_events", householdId)
        case .householdCollectionNotes(let householdId):
            return householdTable("collection_notes", householdId)
        case .householdMulticookSessions(let householdId):
            return householdTable("multicook_sessions", householdId)
        }
    }

    private static func ownTable(_ table: String, _ ownerId: String, _ kinds: [OutboxKind]) -> ReconcileQuery {
        ReconcileQuery(
            table: table,
            idsSql: "SELECT id FROM \(table) WHERE owner_id = ? AND shared_with_household_id IS NULL AND deleted = 0",
            args: [ownerId],
            pendingKinds: kinds
        )
    }

    private static func householdTable(_ table: String, _ householdId: String) -> ReconcileQuery {
        ReconcileQuery(
            table: table,
            idsSql: "SELECT id FROM \(table) WHERE shared_with_household_id = ? AND deleted = 0",
            args: [householdId],
            pendingKinds: []
        )
    }

    private static func deleteIds(_ db: Database, table: String, ids: [String]) throws {
        for start in stride(from: 0, to: ids.count, by: 500) {
            let slice = Array(ids[start..<min(start + 500, ids.count)])
            let ph = Array(repeating: "?", count: slice.count).joined(separator: ",")
            try db.execute(sql: "DELETE FROM \(table) WHERE id IN (\(ph))", arguments: StatementArguments(slice))
        }
    }

    private static func deleteRecipeDependents(_ db: Database, ids: [String], evictingHousehold: Bool) throws {
        for start in stride(from: 0, to: ids.count, by: 500) {
            let slice = Array(ids[start..<min(start + 500, ids.count)])
            let ph = Array(repeating: "?", count: slice.count).joined(separator: ",")
            let args = StatementArguments(slice)
            try db.execute(sql: "DELETE FROM recipe_embeddings WHERE recipe_id IN (\(ph))", arguments: args)
            try db.execute(sql: "DELETE FROM recipe_views WHERE recipe_id IN (\(ph))", arguments: args)
            if !evictingHousehold {
                try db.execute(sql: """
                    DELETE FROM outbox WHERE kind = 'recipe_tag_save' AND entity_id IN (
                        SELECT id FROM recipe_tags WHERE recipe_id IN (\(ph))
                    )
                    """, arguments: args)
                try db.execute(sql: "DELETE FROM recipe_tags WHERE recipe_id IN (\(ph))", arguments: args)
                try db.execute(sql: "DELETE FROM conversion_rules WHERE recipe_id IN (\(ph))", arguments: args)
                try db.execute(sql: "UPDATE cooking_events SET recipe_id = NULL WHERE recipe_id IN (\(ph))", arguments: args)
            }
        }
    }

    private static func hardDeleteRecipes(_ db: Database, ids: [String], evictingHousehold: Bool) throws {
        try deleteRecipeDependents(db, ids: ids, evictingHousehold: evictingHousehold)
        try deleteIds(db, table: "recipes", ids: ids)
    }

    private static func hardDeleteRecipes(_ db: Database, inCollections collectionIds: [String], evictingHousehold: Bool) throws {
        guard !collectionIds.isEmpty else { return }
        var recipeIds: [String] = []
        for start in stride(from: 0, to: collectionIds.count, by: 500) {
            let slice = Array(collectionIds[start..<min(start + 500, collectionIds.count)])
            let ph = Array(repeating: "?", count: slice.count).joined(separator: ",")
            recipeIds += try String.fetchAll(
                db,
                sql: "SELECT id FROM recipes WHERE collection_id IN (\(ph))",
                arguments: StatementArguments(slice)
            )
        }
        try hardDeleteRecipes(db, ids: recipeIds, evictingHousehold: evictingHousehold)
    }

    private static func deleteCollectionNotes(_ db: Database, collectionIds: [String]) throws {
        for start in stride(from: 0, to: collectionIds.count, by: 500) {
            let slice = Array(collectionIds[start..<min(start + 500, collectionIds.count)])
            let ph = Array(repeating: "?", count: slice.count).joined(separator: ",")
            try db.execute(sql: "DELETE FROM collection_notes WHERE collection_id IN (\(ph))", arguments: StatementArguments(slice))
        }
    }

    // MARK: - Internal Helpers

    /// A star or reorder patch can coexist with the latest server body.
    private static func recipeGraphNotPendingSQL(idExpr: String) -> String {
        """
        NOT EXISTS (
            SELECT 1 FROM outbox o
            WHERE o.entity_id = \(idExpr)
              AND (o.kind = 'recipe_delete' OR (o.kind = 'recipe_save' AND o.recipe_starred IS NULL))
        )
        """
    }

    private static func isHouseholdCollection(_ db: Database, collectionId: String) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT shared_with_household_id IS NOT NULL FROM recipe_collections WHERE id = ?",
            arguments: [collectionId]
        ) ?? false
    }

    /// Co-members' cooking events / tags / notes are mirrored with the household marker
    /// and are read-only (RLS would reject the push).
    static func assertNotHouseholdRow(_ db: Database, table: String, id: String) throws {
        let shared = try Bool.fetchOne(
            db,
            sql: "SELECT shared_with_household_id IS NOT NULL FROM \(table) WHERE id = ?",
            arguments: [id]
        ) ?? false
        if shared { throw LibraryRepositoryError.readOnlyHouseholdContent }
    }

    static func assertCollectionWritable(_ db: Database, collectionId: String) throws {
        if try isHouseholdCollection(db, collectionId: collectionId) {
            throw LibraryRepositoryError.readOnlyHouseholdContent
        }
    }

    /// Escapes LIKE wildcards so user input matches literally (use with `ESCAPE '\\'`).
    static func escapeLike(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    static func enqueueOutbox(
        _ db: Database,
        kind: OutboxKind,
        entityId: String,
        collectionId: String?,
        now: Int64,
        recipeStarred: Bool? = nil
    ) throws {
        try db.execute(
            sql: "INSERT INTO outbox (kind, entity_id, collection_id, enqueued_at, recipe_starred) VALUES (?, ?, ?, ?, ?)",
            arguments: [kind.rawValue, entityId, collectionId, now, recipeStarred]
        )
        if kind.isHardDelete {
            try db.execute(
                sql: "INSERT OR REPLACE INTO local_delete_tombstones (entity_id, kind, deleted_at) VALUES (?, ?, ?)",
                arguments: [entityId, kind.rawValue, now]
            )
        }
        let restoredKind: OutboxKind?
        switch kind {
        case .conversionRuleSave: restoredKind = .conversionRuleDelete
        case .cookingEventSave: restoredKind = .cookingEventDelete
        case .collectionNoteSave: restoredKind = .collectionNoteDelete
        case .multicookSessionSave: restoredKind = .multicookSessionDelete
        default: restoredKind = nil
        }
        if let restoredKind {
            try db.execute(
                sql: "DELETE FROM local_delete_tombstones WHERE entity_id = ? AND kind = ?",
                arguments: [entityId, restoredKind.rawValue]
            )
        }
    }
}
