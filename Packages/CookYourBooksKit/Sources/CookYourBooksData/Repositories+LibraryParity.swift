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

public enum LibraryParityError: Error, Sendable, Equatable, LocalizedError {
    case recipeNotFound
    case collectionNotFound

    public var errorDescription: String? {
        switch self {
        case .recipeNotFound: "That recipe no longer exists."
        case .collectionNotFound: "The destination collection no longer exists."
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
        AND (t.owner_id = ? OR t.shared_with_household_id IS NOT NULL)
        AND (c.owner_id = ? OR c.shared_with_household_id IS NOT NULL)
        """

    // MARK: - Tags

    /// Every tag on a visible recipe, with distinct-recipe counts, ordered by
    /// count descending then label ascending.
    public func listAllTagSummaries(ownerId: String) throws -> [TagSummary] {
        try writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT t.label AS label, COUNT(DISTINCT t.recipe_id) AS cnt
                    FROM recipe_tags t
                    \(Self.visibleRecipeJoin)
                    WHERE \(Self.visibleTagWhere)
                    GROUP BY t.label
                    ORDER BY cnt DESC, t.label COLLATE NOCASE ASC
                    """,
                arguments: [ownerId, ownerId]
            )
            return rows.compactMap { row -> TagSummary? in
                guard let label: String = row["label"], let count: Int = row["cnt"] else { return nil }
                return TagSummary(normalized: RecipeTag.normalizeLabel(label), label: label, recipeCount: count)
            }
        }
    }

    /// Visible recipe cards carrying the given tag (normalized before matching).
    public func listRecipeCards(ownerId: String, tagNormalized: String) throws -> [RecipeCard] {
        let normalized = RecipeTag.normalizeLabel(tagNormalized)
        guard !normalized.isEmpty else { return [] }
        return try writer.read { db in
            try RecipeCard.fetchAll(
                db,
                sql: """
                    SELECT
                        r.id, r.collection_id, c.title AS collection_title, r.title,
                        r.description, r.time_estimate, r.book_title, r.page_numbers,
                        r.starred, r.cover_image_path, r.has_content, r.sort_order, r.updated_at
                    FROM recipes r
                    JOIN recipe_collections c ON c.id = r.collection_id AND c.deleted = 0
                    WHERE r.deleted = 0
                      AND (c.owner_id = ? OR c.shared_with_household_id IS NOT NULL)
                      AND EXISTS (
                        SELECT 1 FROM recipe_tags t
                        WHERE t.recipe_id = r.id
                          AND t.deleted = 0
                          AND t.label = ?
                          AND (t.owner_id = ? OR t.shared_with_household_id IS NOT NULL)
                      )
                    ORDER BY r.title COLLATE NOCASE ASC
                    """,
                arguments: [ownerId, normalized, ownerId]
            )
        }
    }

    // MARK: - Moving recipes

    /// Moves a recipe into another collection the caller can write, appending it
    /// to the end of the destination's manual order. Local row + `recipe_save`
    /// outbox entry are written in one transaction; the push sends the new
    /// `collection_id` through `save_recipes_graph` (or the card PATCH when the
    /// body hasn't loaded), whose upsert updates `collection_id` on conflict.
    public func moveRecipe(recipeId: String, toCollectionId: String) throws {
        let now = Self.nowMs()
        try writer.write { db in
            guard var rec = try RecipeRecord.fetchOne(db, key: recipeId), !rec.deleted else {
                throw LibraryParityError.recipeNotFound
            }
            guard rec.collectionId != toCollectionId else { return }
            guard let target = try CollectionRecord.fetchOne(db, key: toCollectionId), !target.deleted else {
                throw LibraryParityError.collectionNotFound
            }
            try Self.assertCollectionWritable(db, collectionId: rec.collectionId)
            try Self.assertCollectionWritable(db, collectionId: target.id)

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

    // MARK: - TOC seeding

    /// Appends body-less placeholder recipes (one per table-of-contents entry)
    /// to a collection, mirroring web `buildCookbookFromForm({ seedToc: true })`.
    /// Returns the number of placeholders written.
    @discardableResult
    public func seedPlaceholderRecipes(collectionId: String, entries: [(title: String, pageNumber: Int?)]) throws -> Int {
        let now = Self.nowMs()
        return try writer.write { db in
            try Self.assertCollectionWritable(db, collectionId: collectionId)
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
}
