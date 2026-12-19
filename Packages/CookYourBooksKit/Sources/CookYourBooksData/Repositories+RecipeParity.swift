import CookYourBooksDomain
import Foundation
import GRDB

// Recipe-detail parity reads (`RecipePage.tsx`): adaptation lineage
// (`listAdaptations` / `useRecipeSummary(parentRecipeId)`) and ingredient →
// recipe cross-reference links (`local/ingredientLinks.ts` +
// `recipe/useRecipeIngredientLinks.ts` / `getRecipeLinkTargets`).

/// Lightweight `{ id, title, collectionId }` projection (web `RecipeSummary`)
/// used for the "Adapted from" link and the "Adaptations (N)" list.
public struct RecipeLineageEntry: Sendable, Hashable, Identifiable {
    public let id: String
    public let title: String
    public let collectionId: String
    public let hasContent: Bool

    public init(id: String, title: String, collectionId: String, hasContent: Bool) {
        self.id = id
        self.title = title
        self.collectionId = collectionId
        self.hasContent = hasContent
    }
}

/// A live, readable link target for one ingredient (web `IngredientLinkTarget`).
public struct IngredientLinkTarget: Sendable, Hashable {
    public let ingredientId: String
    public let recipeId: String
    public let collectionId: String
    public let title: String
    /// The target is a TOC placeholder (`has_content = 0`) — style it distinctly.
    public let isPlaceholder: Bool

    public init(ingredientId: String, recipeId: String, collectionId: String, title: String, isPlaceholder: Bool) {
        self.ingredientId = ingredientId
        self.recipeId = recipeId
        self.collectionId = collectionId
        self.title = title
        self.isPlaceholder = isPlaceholder
    }
}

/// Result of resolving a recipe's ingredient links for display.
public struct RecipeIngredientLinkResolution: Sendable, Hashable {
    /// The recipe with auto-links filled in and dead links cleared. For display
    /// only — never persisted by the resolver (co-members' recipes are read-only).
    public let recipe: Recipe
    /// Readable targets keyed by ingredient id. An ingredient absent from this
    /// map must render as plain text (no link).
    public let targets: [String: IngredientLinkTarget]
    /// Ingredients whose stored `linkedRecipeId` points at a deleted / missing recipe.
    public let deadLinkIngredientIds: Set<String>
    /// Ingredients that gained an `auto` link during this resolution.
    public let autoLinkedIngredientIds: Set<String>

    public init(
        recipe: Recipe,
        targets: [String: IngredientLinkTarget],
        deadLinkIngredientIds: Set<String>,
        autoLinkedIngredientIds: Set<String>
    ) {
        self.recipe = recipe
        self.targets = targets
        self.deadLinkIngredientIds = deadLinkIngredientIds
        self.autoLinkedIngredientIds = autoLinkedIngredientIds
    }

    public func target(for ingredientId: String) -> IngredientLinkTarget? { targets[ingredientId] }
}

private extension Ingredient {
    /// Copy with a different cross-reference link (immutable transformation).
    func withLink(_ recipeId: String?, source: LinkSource?) -> Ingredient {
        Ingredient(
            id: id, type: type, name: name, quantity: quantity, preparation: preparation,
            notes: notes, description: description, linkedRecipeId: recipeId, linkSource: source
        )
    }
}

private extension Recipe {
    /// Copy with a replaced ingredient list (immutable transformation).
    func withIngredients(_ newIngredients: [Ingredient]) -> Recipe {
        Recipe(
            id: id, title: title, servings: servings, ingredients: newIngredients,
            instructions: instructions, notes: notes, parentRecipeId: parentRecipeId,
            description: description, timeEstimate: timeEstimate, equipment: equipment,
            bookTitle: bookTitle, pageNumbers: pageNumbers, sourceImageText: sourceImageText,
            sourceUrl: sourceUrl, starred: starred, coverImagePath: coverImagePath
        )
    }
}

extension LibraryRepository {
    /// Visibility predicate for a recipe row `r` joined to its collection `c`:
    /// live recipe, live collection the viewer owns or the viewer's *active*
    /// household shares. Binds `(ownerId, householdId)` — see
    /// `visibilityArguments`. A nil household binds SQL `NULL`, and
    /// `shared_with_household_id = NULL` is never true, so stale cached rows
    /// from a previous household are never admitted.
    private static let visibleRecipeWhere = """
        r.deleted = 0 AND c.deleted = 0
        AND (c.owner_id = ? OR c.shared_with_household_id = ?)
        """

    private static func visibilityArguments(ownerId: String, householdId: String?) -> StatementArguments {
        let household: DatabaseValueConvertible? = householdId.flatMap { $0.isEmpty ? nil : $0 }
        return [ownerId, household]
    }

    // MARK: - Adaptation lineage

    /// Direct adaptations of a recipe (`parent_recipe_id = parent`), regardless
    /// of collection, title-ordered — web `listAdaptations`.
    public func listChildAdaptations(
        parentRecipeId: String,
        ownerId: String,
        householdId: String? = nil
    ) throws -> [RecipeLineageEntry] {
        try writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT r.id, r.title, r.collection_id, r.has_content
                    FROM recipes r
                    JOIN recipe_collections c ON c.id = r.collection_id
                    WHERE r.parent_recipe_id = ? AND r.id <> ? AND \(Self.visibleRecipeWhere)
                    ORDER BY r.title COLLATE NOCASE ASC, r.id ASC
                    """,
                arguments: [parentRecipeId, parentRecipeId]
                    + Self.visibilityArguments(ownerId: ownerId, householdId: householdId)
            ).map(Self.lineageEntry)
        }
    }

    /// The readable parent of an adaptation (nil when unset, deleted, or not
    /// visible to the viewer) — web `useRecipeSummary(recipe.parentRecipeId)`.
    public func fetchLineageEntry(
        recipeId: String,
        ownerId: String,
        householdId: String? = nil
    ) throws -> RecipeLineageEntry? {
        try writer.read { db in
            try Row.fetchOne(
                db,
                sql: """
                    SELECT r.id, r.title, r.collection_id, r.has_content
                    FROM recipes r
                    JOIN recipe_collections c ON c.id = r.collection_id
                    WHERE r.id = ? AND \(Self.visibleRecipeWhere)
                    """,
                arguments: [recipeId]
                    + Self.visibilityArguments(ownerId: ownerId, householdId: householdId)
            ).map(Self.lineageEntry)
        }
    }

    private static func lineageEntry(_ row: Row) -> RecipeLineageEntry {
        RecipeLineageEntry(
            id: row["id"], title: row["title"], collectionId: row["collection_id"],
            hasContent: row["has_content"]
        )
    }

    // MARK: - Cover removal guard

    /// Whether another live recipe or collection still points at `path`
    /// (copies keep their source's cover path), so removing one recipe's cover
    /// must not delete the shared storage object.
    public func isCoverPathReferenced(_ path: String, excludingRecipeId: String) throws -> Bool {
        try writer.read { db in
            let recipes = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM recipes WHERE cover_image_path = ? AND id <> ? AND deleted = 0",
                arguments: [path, excludingRecipeId]
            ) ?? 0
            let collections = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM recipe_collections WHERE cover_image_path = ? AND deleted = 0",
                arguments: [path]
            ) ?? 0
            return recipes + collections > 0
        }
    }

    // MARK: - Ingredient → recipe cross-reference links

    /// Resolve a recipe's ingredient links for display (reads only):
    /// - fills currently-unlinked, auto-managed ingredients with a same-collection
    ///   match (`RecipeLinks.resolveIngredientLink`; `manual`/`dismissed` untouched),
    /// - drops stored links whose target is deleted / missing / unreadable
    ///   (a dead `auto` link may be re-resolved to a live match),
    /// - flags placeholder targets (`!hasContent`) so the UI styles them distinctly.
    public func resolveRecipeIngredientLinks(
        recipe: Recipe,
        collectionId: String,
        ownerId: String,
        householdId: String? = nil
    ) throws -> RecipeIngredientLinkResolution {
        try writer.read { db in
            let linkedIds = Set(recipe.ingredients.compactMap { ing -> String? in
                ing.linkSource == .dismissed ? nil : ing.linkedRecipeId
            })
            let live = try Self.liveTargets(db, ids: linkedIds, ownerId: ownerId, householdId: householdId)

            var index: RecipeLinks.TitleIndex?
            var collectionTargets: [String: TargetRow] = [:]
            func titleIndex() throws -> RecipeLinks.TitleIndex {
                if let index { return index }
                let rows = try Self.collectionTitleRows(
                    db, collectionId: collectionId, ownerId: ownerId, householdId: householdId
                )
                for row in rows { collectionTargets[row.id] = row }
                let built = RecipeLinks.buildTitleIndex(rows.map {
                    CollectionTitleEntry(recipeId: $0.id, title: $0.title, hasContent: $0.hasContent)
                })
                index = built
                return built
            }

            var targets: [String: IngredientLinkTarget] = [:]
            var dead: Set<String> = []
            var autoLinked: Set<String> = []
            var next: [Ingredient] = []
            next.reserveCapacity(recipe.ingredients.count)

            for ing in recipe.ingredients {
                if ing.linkSource == .dismissed {
                    next.append(ing)
                    continue
                }
                var current = ing
                if let linked = ing.linkedRecipeId {
                    if let t = live[linked] {
                        targets[ing.id] = t.target(for: ing.id)
                        next.append(ing)
                        continue
                    }
                    dead.insert(ing.id)
                    current = ing.withLink(nil, source: ing.linkSource == .manual ? .manual : nil)
                }
                // Manual intent is never overridden — a dead manual link renders as plain text.
                if current.linkSource == .manual {
                    next.append(current)
                    continue
                }
                let idx = try titleIndex()
                if let match = RecipeLinks.resolveIngredientLink(
                    ingredientName: current.name, hostRecipeId: recipe.id,
                    hostTitle: recipe.title, index: idx
                ), let row = collectionTargets[match.recipeId] {
                    current = current.withLink(match.recipeId, source: .auto)
                    targets[ing.id] = row.target(for: ing.id)
                    autoLinked.insert(ing.id)
                }
                next.append(current)
            }

            return RecipeIngredientLinkResolution(
                recipe: recipe.withIngredients(next),
                targets: targets,
                deadLinkIngredientIds: dead,
                autoLinkedIngredientIds: autoLinked
            )
        }
    }

    /// Save-time forward-linking — port of web `applyLinksToRecipe`: (re)resolve
    /// every auto-managed ingredient (`linkSource` nil or `auto`) against the
    /// recipe's own collection; `manual`/`dismissed` entries are preserved.
    /// Writes nothing; call before `saveRecipe` so the link rides the first push.
    /// Only targets visible to `ownerId` / the active `householdId` are linked.
    public func applyIngredientLinks(
        to recipe: Recipe,
        collectionId: String,
        ownerId: String,
        householdId: String? = nil
    ) throws -> Recipe {
        guard recipe.ingredients.contains(where: { $0.linkSource == nil || $0.linkSource == .auto }) else {
            return recipe
        }
        let rows = try writer.read { db in
            try Self.collectionTitleRows(db, collectionId: collectionId, ownerId: ownerId, householdId: householdId)
        }
        let index = RecipeLinks.buildTitleIndex(rows.map {
            CollectionTitleEntry(recipeId: $0.id, title: $0.title, hasContent: $0.hasContent)
        })
        var changed = false
        let ingredients = recipe.ingredients.map { ing -> Ingredient in
            if ing.linkSource == .manual || ing.linkSource == .dismissed { return ing }
            let match = RecipeLinks.resolveIngredientLink(
                ingredientName: ing.name, hostRecipeId: recipe.id, hostTitle: recipe.title, index: index
            )
            let nextLinked = match?.recipeId
            let nextSource: LinkSource? = match == nil ? nil : .auto
            if ing.linkedRecipeId == nextLinked && ing.linkSource == nextSource { return ing }
            changed = true
            return ing.withLink(nextLinked, source: nextSource)
        }
        return changed ? recipe.withIngredients(ingredients) : recipe
    }

    private struct TargetRow {
        let id: String
        let title: String
        let collectionId: String
        let hasContent: Bool

        func target(for ingredientId: String) -> IngredientLinkTarget {
            IngredientLinkTarget(
                ingredientId: ingredientId, recipeId: id, collectionId: collectionId,
                title: title, isPlaceholder: !hasContent
            )
        }
    }

    private static func collectionTitleRows(
        _ db: Database,
        collectionId: String,
        ownerId: String,
        householdId: String?
    ) throws -> [TargetRow] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT r.id, r.title, r.collection_id, r.has_content
                FROM recipes r
                JOIN recipe_collections c ON c.id = r.collection_id
                WHERE r.collection_id = ? AND \(visibleRecipeWhere)
                """,
            arguments: [collectionId] + visibilityArguments(ownerId: ownerId, householdId: householdId)
        ).map { TargetRow(id: $0["id"], title: $0["title"], collectionId: $0["collection_id"], hasContent: $0["has_content"]) }
    }

    private static func liveTargets(
        _ db: Database,
        ids: Set<String>,
        ownerId: String,
        householdId: String?
    ) throws -> [String: TargetRow] {
        guard !ids.isEmpty else { return [:] }
        var out: [String: TargetRow] = [:]
        let sorted = ids.sorted()
        for start in stride(from: 0, to: sorted.count, by: 500) {
            let slice = Array(sorted[start..<min(start + 500, sorted.count)])
            let marks = Array(repeating: "?", count: slice.count).joined(separator: ",")
            var args = StatementArguments(slice)
            args += visibilityArguments(ownerId: ownerId, householdId: householdId)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT r.id, r.title, r.collection_id, r.has_content
                    FROM recipes r
                    JOIN recipe_collections c ON c.id = r.collection_id
                    WHERE r.id IN (\(marks)) AND \(visibleRecipeWhere)
                    """,
                arguments: args
            )
            for row in rows {
                let t = TargetRow(id: row["id"], title: row["title"], collectionId: row["collection_id"], hasContent: row["has_content"])
                out[t.id] = t
            }
        }
        return out
    }
}
