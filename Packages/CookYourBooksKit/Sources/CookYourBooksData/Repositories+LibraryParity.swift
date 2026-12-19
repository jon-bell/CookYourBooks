import CookYourBooksDomain
import Foundation
import GRDB

/// One tag across the visible library (own + household-shared), with how many
/// distinct visible recipes carry it. Mirrors the web `TagFilterBar` source.
public struct TagSummary: Sendable, Identifiable, Hashable {
    /// `RecipeTag.normalizeLabel` form — the identity used for lookups.
    public let normalized: String
    /// Display label (labels are stored normalized, so this is the stored label).
    public let label: String
    public let recipeCount: Int

    public var id: String { normalized }

    public init(normalized: String, label: String, recipeCount: Int) {
        self.normalized = normalized
        self.label = label
        self.recipeCount = recipeCount
    }
}

/// One card in the library-wide cover gallery (web `GalleryRecipeSummary`):
/// the recipe card plus the owning book's author (for "search by book") and
/// this device's local view stats (for the default "Most viewed" order).
public struct GalleryRecipeCard: Sendable, Hashable, Identifiable {
    public let card: RecipeCard
    public let collectionAuthor: String?
    public let viewCount: Int
    /// Latest local `recipe_views.viewed_at` (ms), nil when never opened here.
    public let lastViewedAt: Int64?

    public var id: String { card.id }

    public init(card: RecipeCard, collectionAuthor: String?, viewCount: Int, lastViewedAt: Int64?) {
        self.card = card
        self.collectionAuthor = collectionAuthor
        self.viewCount = viewCount
        self.lastViewedAt = lastViewedAt
    }
}

/// "Recently made" ordering shared by every list surface (web `sortByLastMade`):
/// newest `YYYY-MM-DD` first, never-made last, ties by title.
public enum RecentlyMadeOrder {
    public static func sorted<T>(
        _ items: [T],
        lastMade: [String: String],
        id: (T) -> String,
        title: (T) -> String
    ) -> [T] {
        items.sorted { a, b in
            let da = lastMade[id(a)] ?? ""
            let db = lastMade[id(b)] ?? ""
            if da != db { return da > db }
            return title(a).localizedStandardCompare(title(b)) == .orderedAscending
        }
    }
}

/// Groups empty collections (`recipeCount == 0`) at the bottom while preserving
/// the caller's chosen sort order within both the non-empty and empty groups.
public enum CollectionGrouping {
    public static func partitionEmptyLast(
        _ items: [CollectionSummary]
    ) -> (nonEmpty: [CollectionSummary], empty: [CollectionSummary]) {
        var nonEmpty: [CollectionSummary] = []
        var empty: [CollectionSummary] = []
        nonEmpty.reserveCapacity(items.count)
        for item in items {
            if item.recipeCount == 0 {
                empty.append(item)
            } else {
                nonEmpty.append(item)
            }
        }
        return (nonEmpty, empty)
    }

    public static func emptyLast(_ items: [CollectionSummary]) -> [CollectionSummary] {
        let parts = partitionEmptyLast(items)
        return parts.nonEmpty + parts.empty
    }
}

public enum LibraryParityError: Error, Sendable, Equatable, LocalizedError {
    case recipeNotFound
    case collectionNotFound
    case collectionNotWritable

    public var errorDescription: String? {
        switch self {
        case .recipeNotFound: "That recipe no longer exists."
        case .collectionNotFound: "That collection no longer exists."
        case .collectionNotWritable: "You can only change collections you own."
        }
    }
}

extension LibraryRepository {
    /// Visibility predicate shared by the tag queries: a live recipe in a live
    /// collection the viewer owns or that a household co-member shares.
    private static let visibleRecipeJoin = """
        JOIN recipes r ON r.id = t.recipe_id AND r.deleted = 0
        JOIN recipe_collections c ON c.id = r.collection_id AND c.deleted = 0
        """
    private static let visibleTagWhere = """
        t.deleted = 0
        AND (t.owner_id = ? OR t.shared_with_household_id = ?)
        AND (c.owner_id = ? OR c.shared_with_household_id = ?)
        """
    private static let normalizedTagLabel = DatabaseFunction(
        "cyb_normalized_tag_label", argumentCount: 1, pure: true
    ) { values in
        String.fromDatabaseValue(values[0]).map(RecipeTag.normalizeLabel)
    }

    /// Emits once initially and after committed changes to the library's browse data.
    public func observeLibraryChanges() -> AsyncThrowingStream<Void, Error> {
        let observation = DatabaseRegionObservation(tracking:
            CollectionRecord.all(), RecipeRecord.all(), RecipeTagRecord.all(),
            CollectionNoteRecord.all(), CookingEventRecord.all(), Table<Row>("recipe_views")
        )
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let token = observation.start(in: writer, onError: { continuation.finish(throwing: $0) }) { _ in
                continuation.yield(())
            }
            continuation.onTermination = { _ in token.cancel() }
            continuation.yield(())
        }
    }

    public func visibleCollectionIDs(ownerId: String, householdId: String?) throws -> Set<String> {
        try writer.read { db in
            try Set(String.fetchAll(
                db,
                sql: """
                    SELECT id FROM recipe_collections
                    WHERE deleted = 0 AND (owner_id = ? OR shared_with_household_id = ?)
                    """,
                arguments: [ownerId, householdId]
            ))
        }
    }

    public func listVisibleRecentlyViewed(ownerId: String, householdId: String?, limit: Int = 50) throws -> [RecipeCard] {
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
                        FROM recipe_views GROUP BY recipe_id
                    ) rv
                    JOIN recipes r ON r.id = rv.recipe_id AND r.deleted = 0
                    JOIN recipe_collections c ON c.id = r.collection_id AND c.deleted = 0
                    WHERE c.owner_id = ? OR c.shared_with_household_id = ?
                    ORDER BY rv.last_viewed DESC, r.id
                    LIMIT ?
                    """,
                arguments: [ownerId, householdId, limit]
            )
        }
    }

    // MARK: - Tags

    public func listAllTagSummaries(ownerId: String, householdId: String? = nil) throws -> [TagSummary] {
        try writer.read { db in
            db.add(function: Self.normalizedTagLabel)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT cyb_normalized_tag_label(t.label) AS normalized, COUNT(DISTINCT t.recipe_id) AS cnt
                    FROM recipe_tags t
                    \(Self.visibleRecipeJoin)
                    WHERE \(Self.visibleTagWhere) AND cyb_normalized_tag_label(t.label) <> ''
                    GROUP BY normalized
                    ORDER BY cnt DESC, normalized COLLATE NOCASE ASC
                    """,
                arguments: [ownerId, householdId, ownerId, householdId]
            )
            return rows.map { row in
                let label: String = row["normalized"]
                return TagSummary(normalized: label, label: label, recipeCount: row["cnt"])
            }
        }
    }

    public func listRecipeCards(ownerId: String, tagNormalized: String, householdId: String? = nil) throws -> [RecipeCard] {
        let normalized = RecipeTag.normalizeLabel(tagNormalized)
        guard !normalized.isEmpty else { return [] }
        return try writer.read { db in
            db.add(function: Self.normalizedTagLabel)
            return try RecipeCard.fetchAll(
                db,
                sql: """
                    SELECT
                        r.id, r.collection_id, c.title AS collection_title, r.title,
                        r.description, r.time_estimate, r.book_title, r.page_numbers,
                        r.starred, r.cover_image_path, r.has_content, r.sort_order, r.updated_at
                    FROM recipes r
                    JOIN recipe_collections c ON c.id = r.collection_id AND c.deleted = 0
                    WHERE r.deleted = 0
                      AND (c.owner_id = ? OR c.shared_with_household_id = ?)
                      AND EXISTS (
                        SELECT 1 FROM recipe_tags t
                        WHERE t.recipe_id = r.id
                          AND t.deleted = 0
                          AND cyb_normalized_tag_label(t.label) = ?
                          AND (t.owner_id = ? OR t.shared_with_household_id = ?)
                      )
                    ORDER BY r.title COLLATE NOCASE ASC, r.id
                    """,
                arguments: [ownerId, householdId, normalized, ownerId, householdId]
            )
        }
    }

    // MARK: - Moving recipes

    /// Moves a recipe into another collection the caller can write, appending it
    /// to the end of the destination's manual order. Local row + `recipe_save`
    /// outbox entry are written in one transaction; the push sends the new
    /// `collection_id` through `save_recipes_graph` (or the card PATCH when the
    /// body hasn't loaded), whose upsert updates `collection_id` on conflict.
    public func moveRecipe(recipeId: String, toCollectionId: String, ownerId: String? = nil) throws {
        let now = Self.nowMs()
        try writer.write { db in
            guard var rec = try RecipeRecord.fetchOne(db, key: recipeId), !rec.deleted else {
                throw LibraryParityError.recipeNotFound
            }
            guard rec.collectionId != toCollectionId else { return }
            let source = try Self.writableCollection(db, id: rec.collectionId)
            let target = try Self.writableCollection(db, id: toCollectionId)
            guard source.ownerId == target.ownerId, ownerId == nil || ownerId == source.ownerId else {
                throw LibraryParityError.collectionNotWritable
            }
            try Self.orderMovePrerequisites(db, recipeId: recipeId, targetId: target.id)

            let maxOrder = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(sort_order), -1) FROM recipes WHERE collection_id = ? AND deleted = 0",
                arguments: [toCollectionId]
            ) ?? -1
            rec.collectionId = toCollectionId
            rec.sortOrder = maxOrder + 1
            rec.updatedAt = now
            try rec.update(db)
            try Self.enqueueOutbox(db, kind: .recipeSave, entityId: rec.id, collectionId: toCollectionId, now: now)
        }
    }

    // MARK: - Bulk renaming recipes

    /// Bulk-renames recipes inside a single writable collection in one SQLite
    /// transaction, updating ONLY `title` and `updated_at` and enqueueing
    /// `recipe_save` for each changed row.
    ///
    /// Safe for progressive-snapshot cards whose body hasn't arrived yet
    /// (`isBodyLoaded == false`): `ingredients`, `instructions`, `ingredients_text`,
    /// `has_content`, `cover_image_path`, `starred`, and tags are untouched, and
    /// `SyncEngine` replays unloaded-body saves as a card-level PATCH rather than
    /// `save_recipes_graph`.
    ///
    /// Returns the number of recipes actually renamed.
    @discardableResult
    public func renameRecipes(
        collectionId: String,
        renames: [(recipeId: String, title: String)],
        ownerId: String? = nil
    ) throws -> Int {
        guard !renames.isEmpty else { return 0 }
        let now = Self.nowMs()
        return try writer.write { db in
            let collection = try Self.writableCollection(db, id: collectionId)
            guard ownerId == nil || ownerId == collection.ownerId else {
                throw LibraryParityError.collectionNotWritable
            }
            var changed = 0
            for entry in renames {
                let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                guard let rec = try RecipeRecord.fetchOne(db, key: entry.recipeId),
                      !rec.deleted,
                      rec.collectionId == collectionId,
                      rec.title != trimmed
                else { continue }
                try db.execute(
                    sql: "UPDATE recipes SET title = ?, updated_at = ? WHERE id = ? AND collection_id = ? AND deleted = 0",
                    arguments: [trimmed, now, entry.recipeId, collectionId]
                )
                if db.changesCount > 0 {
                    try Self.enqueueOutbox(db, kind: .recipeSave, entityId: entry.recipeId, collectionId: collectionId, now: now)
                    changed += 1
                }
            }
            return changed
        }
    }

    /// Queues deletion after earlier recipe moves. A stale collection save
    /// reads today's tombstone and would otherwise push a premature DELETE.
    public func deleteCollection(id: String, ownerId: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            let collection = try Self.writableCollection(db, id: id)
            guard collection.ownerId == ownerId else { throw LibraryParityError.collectionNotWritable }
            try db.execute(sql: """
                DELETE FROM outbox
                WHERE (kind = 'collection_save' AND entity_id = ?)
                   OR (kind = 'collection_note_save' AND entity_id IN (
                        SELECT id FROM collection_notes WHERE collection_id = ?
                   ))
                """, arguments: [id, id])
            try db.execute(
                sql: "UPDATE recipe_collections SET deleted = 1, updated_at = ? WHERE id = ?",
                arguments: [now, id]
            )
            try db.execute(
                sql: "UPDATE collection_notes SET deleted = 1, updated_at = ? WHERE collection_id = ?",
                arguments: [now, id]
            )
            try Self.cascadeRecipeDeletion(db, matching: "SELECT id FROM recipes WHERE collection_id = ?", value: id, now: now)
            try Self.enqueueOutbox(db, kind: .collectionDelete, entityId: id, collectionId: nil, now: now)
        }
    }

    public func deleteRecipe(id: String, ownerId: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            guard let recipe = try RecipeRecord.fetchOne(db, key: id), !recipe.deleted else {
                throw LibraryParityError.recipeNotFound
            }
            let collection = try Self.writableCollection(db, id: recipe.collectionId)
            guard collection.ownerId == ownerId else { throw LibraryParityError.collectionNotWritable }
            try Self.cascadeRecipeDeletion(db, matching: "SELECT id FROM recipes WHERE id = ?", value: id, now: now)
            try Self.enqueueOutbox(db, kind: .recipeDelete, entityId: id, collectionId: collection.id, now: now)
        }
    }

    /// Matches Supabase cascades locally and drops child saves that would fail
    /// when their parent was deleted before its first push.
    private static func cascadeRecipeDeletion(_ db: Database, matching selection: String, value: String, now: Int64) throws {
        try db.execute(sql: """
            DELETE FROM outbox
            WHERE (kind IN ('recipe_save', 'recipe_reorder', 'recipe_delete', 'embedding_push') AND entity_id IN (\(selection)))
               OR (kind = 'recipe_tag_save' AND entity_id IN (
                    SELECT id FROM recipe_tags WHERE recipe_id IN (\(selection))
               ))
            """, arguments: [value, value])
        try db.execute(
            sql: "UPDATE recipe_tags SET deleted = 1, updated_at = ? WHERE recipe_id IN (\(selection))",
            arguments: [now, value]
        )
        try db.execute(
            sql: "UPDATE recipes SET parent_recipe_id = NULL WHERE parent_recipe_id IN (\(selection))",
            arguments: [value]
        )
        try db.execute(
            sql: "UPDATE cooking_events SET recipe_id = NULL WHERE recipe_id IN (\(selection))",
            arguments: [value]
        )
        try db.execute(sql: "DELETE FROM recipe_embeddings WHERE recipe_id IN (\(selection))", arguments: [value])
        try db.execute(
            sql: "UPDATE recipes SET deleted = 1, updated_at = ? WHERE id IN (\(selection))",
            arguments: [now, value]
        )
    }

    // MARK: - TOC seeding

    /// Appends body-less placeholder recipes (one per table-of-contents entry)
    /// to a collection, mirroring web `buildCookbookFromForm({ seedToc: true })`.
    /// Returns the number of placeholders written.
    @discardableResult
    public func seedPlaceholderRecipes(collectionId: String, entries: [(title: String, pageNumber: Int?)]) throws -> Int {
        try writer.write { db in
            _ = try Self.writableCollection(db, id: collectionId)
            return try Self.insertPlaceholders(db, collectionId: collectionId, entries: entries, now: Self.nowMs())
        }
    }

    /// Creates the collection and its TOC in the same transaction and push order.
    public func createCollectionWithToc(
        _ collection: RecipeCollection, ownerId: String, entries: [(title: String, pageNumber: Int?)]
    ) throws {
        let now = Self.nowMs()
        try writer.write { db in
            let record = CollectionRecord(domain: collection, ownerId: ownerId, updatedAt: now)
            try record.insert(db)
            try Self.enqueueOutbox(db, kind: .collectionSave, entityId: record.id, collectionId: nil, now: now)
            _ = try Self.insertPlaceholders(db, collectionId: record.id, entries: entries, now: now)
        }
    }

    /// Checks whether the server still needs the collection's queued writes.
    public func hasPendingCollectionWrite(id: String) throws -> Bool {
        try writer.read { db in
            try Self.hasPendingCollectionWrite(db, id: id)
        }
    }

    /// Mirrors a successful online visibility edit without replaying it through the outbox.
    public func mirrorCollectionVisibility(id: String, ownerId: String, isPublic: Bool, updatedAt: Int64) throws {
        try writer.write { db in
            let current = try Self.writableCollection(db, id: id)
            guard current.ownerId == ownerId else { throw LibraryParityError.collectionNotWritable }
            try db.execute(
                sql: """
                    UPDATE recipe_collections SET is_public = ?, updated_at = MAX(updated_at, ?)
                    WHERE id = ?
                    """,
                arguments: [isPublic, updatedAt, id]
            )
        }
    }

    private static func hasPendingCollectionWrite(_ db: Database, id: String) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS (SELECT 1 FROM outbox WHERE entity_id = ? AND kind IN ('collection_save', 'collection_delete'))",
            arguments: [id]
        ) ?? false
    }

    private static func writableCollection(_ db: Database, id: String) throws -> CollectionRecord {
        guard let collection = try CollectionRecord.fetchOne(db, key: id), !collection.deleted else {
            throw LibraryParityError.collectionNotFound
        }
        try Self.assertCollectionWritable(db, collectionId: id)
        return collection
    }

    /// An earlier recipe save reads the recipe's latest parent when pushed.
    /// Promote a pending destination save ahead of it, keeping other writes in
    /// FIFO order and assigning fresh IDs so an in-flight acknowledgement
    /// cannot remove the reordered writes.
    private static func orderMovePrerequisites(_ db: Database, recipeId: String, targetId: String) throws {
        guard let recipeSave = try Int64.fetchOne(
            db, sql: "SELECT MIN(id) FROM outbox WHERE kind = 'recipe_save' AND entity_id = ?", arguments: [recipeId]
        ), let destinationSave = try Int64.fetchOne(
            db, sql: "SELECT MIN(id) FROM outbox WHERE kind = 'collection_save' AND entity_id = ?", arguments: [targetId]
        ), recipeSave < destinationSave else { return }

        let lastOldId = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM outbox") ?? destinationSave
        try db.execute(sql: """
            INSERT INTO outbox (kind, entity_id, collection_id, enqueued_at, attempts, last_error)
            SELECT kind, entity_id, collection_id, enqueued_at, attempts, last_error
            FROM outbox WHERE id >= ? ORDER BY (id = ?) DESC, id ASC
            """, arguments: [recipeSave, destinationSave])
        try db.execute(sql: "DELETE FROM outbox WHERE id BETWEEN ? AND ?", arguments: [recipeSave, lastOldId])
    }

    private static func insertPlaceholders(
        _ db: Database, collectionId: String, entries: [(title: String, pageNumber: Int?)], now: Int64
    ) throws -> Int {
        var order = (try Int.fetchOne(
            db,
            sql: "SELECT COALESCE(MAX(sort_order), -1) FROM recipes WHERE collection_id = ? AND deleted = 0",
            arguments: [collectionId]
        ) ?? -1) + 1
        var written = 0
        for entry in entries {
            let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let recipe = Recipe(title: title, pageNumbers: entry.pageNumber.map { [$0] })
            let record = RecipeRecord(domain: recipe, collectionId: collectionId, sortOrder: order, updatedAt: now)
            try record.insert(db)
            try Self.enqueueOutbox(db, kind: .recipeSave, entityId: recipe.id, collectionId: collectionId, now: now)
            order += 1
            written += 1
        }
        return written
    }
}

// MARK: - Browse parity: recently made, gallery, in-collection search

extension LibraryRepository {
    /// recipe_id → latest COOKED `event_date` (`YYYY-MM-DD`) across own +
    /// household-shared events. Port of web `lastMadeByRecipe`; one map serves
    /// every "Recently made" sort.
    public func lastMadeByRecipe(ownerId: String, householdId: String? = nil) throws -> [String: String] {
        try writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT recipe_id, MAX(event_date) AS last_made
                    FROM cooking_events
                    WHERE deleted = 0 AND status = 'COOKED' AND recipe_id IS NOT NULL
                      AND event_date <> ''
                      AND (owner_id = ? OR shared_with_household_id = ?)
                    GROUP BY recipe_id
                    """,
                arguments: [ownerId, householdId]
            )
            var out: [String: String] = [:]
            for row in rows {
                let id: String = row["recipe_id"]
                let date: String = row["last_made"]
                out[id] = date
            }
            return out
        }
    }

    /// collection_id → newest COOKED `event_date` across the collection's live
    /// recipes (web `LibraryCollectionSummary.lastMadeAt`).
    public func lastMadeByCollection(ownerId: String, householdId: String? = nil) throws -> [String: String] {
        try writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT r.collection_id, MAX(ce.event_date) AS last_made
                    FROM cooking_events ce
                    JOIN recipes r ON r.id = ce.recipe_id AND r.deleted = 0
                    WHERE ce.deleted = 0 AND ce.status = 'COOKED' AND ce.event_date <> ''
                      AND (ce.owner_id = ? OR ce.shared_with_household_id = ?)
                    GROUP BY r.collection_id
                    """,
                arguments: [ownerId, householdId]
            )
            var out: [String: String] = [:]
            for row in rows {
                let id: String = row["collection_id"]
                let date: String = row["last_made"]
                out[id] = date
            }
            return out
        }
    }

    /// Ids of a collection's live recipes whose title OR any ingredient name
    /// contains `query` (case-insensitive, literal — `%`/`_` are not wildcards).
    /// Port of `CollectionRecipeBrowser.recipeMatches`; `ingredients_text` is
    /// the lowercased newline-joined ingredient-name column. A blank query
    /// matches every recipe.
    public func searchCollectionRecipeIds(collectionId: String, query: String) throws -> Set<String> {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return try writer.read { db in
            if q.isEmpty {
                return try Set(String.fetchAll(
                    db,
                    sql: "SELECT id FROM recipes WHERE collection_id = ? AND deleted = 0",
                    arguments: [collectionId]
                ))
            }
            let pattern = "%\(Self.escapeLike(q))%"
            return try Set(String.fetchAll(
                db,
                sql: """
                    SELECT id FROM recipes
                    WHERE collection_id = ? AND deleted = 0
                      AND (swiftLowercaseString(title) LIKE ? ESCAPE '\\'
                           OR ingredients_text LIKE ? ESCAPE '\\')
                    """,
                arguments: [collectionId, pattern, pattern]
            ))
        }
    }

    /// Library-wide gallery (web `listGalleryRecipes`): visible recipes (own +
    /// the current household's shared ones), ordered by this device's view
    /// count, then most-recent view, then title. `hasContentOnly` drops TOC
    /// placeholders like the web Recipes page; `starredOnly` narrows to favorites.
    public func listGalleryRecipes(
        ownerId: String,
        householdId: String? = nil,
        starredOnly: Bool = false,
        hasContentOnly: Bool = true
    ) throws -> [GalleryRecipeCard] {
        try writer.read { db in
            var filters = [
                "r.deleted = 0",
                "(c.owner_id = ? OR c.shared_with_household_id = ?)",
            ]
            if starredOnly { filters.append("r.starred = 1") }
            if hasContentOnly { filters.append("r.has_content = 1") }
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT
                        r.id, r.collection_id, c.title AS collection_title, r.title,
                        r.description, r.time_estimate, r.book_title, r.page_numbers,
                        r.starred, r.cover_image_path, r.has_content, r.sort_order, r.updated_at,
                        c.author AS collection_author,
                        COALESCE(v.cnt, 0) AS view_count, v.last_viewed AS last_viewed
                    FROM recipes r
                    JOIN recipe_collections c ON c.id = r.collection_id AND c.deleted = 0
                    LEFT JOIN (
                        SELECT recipe_id, COUNT(*) AS cnt, MAX(viewed_at) AS last_viewed
                        FROM recipe_views GROUP BY recipe_id
                    ) v ON v.recipe_id = r.id
                    WHERE \(filters.joined(separator: " AND "))
                    ORDER BY (COALESCE(v.cnt, 0) > 0) DESC, COALESCE(v.cnt, 0) DESC,
                             v.last_viewed DESC, r.title COLLATE NOCASE ASC, r.id
                    """,
                arguments: [ownerId, householdId]
            )
            return try rows.map { row in
                GalleryRecipeCard(
                    card: try RecipeCard(row: row),
                    collectionAuthor: row["collection_author"],
                    viewCount: row["view_count"],
                    lastViewedAt: row["last_viewed"]
                )
            }
        }
    }
}
