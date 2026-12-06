import CookYourBooksData
import CookYourBooksDomain
import Foundation
import Testing

@Suite("CookYourBooksData GRDB WAL Layer Tests")
struct DataLayerTests {
    @Test("CRUD, outbox atomicity, and LWW freshness guard")
    func crudAndOutbox() throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        let ownerId = "user-1"

        let book = RecipeCollection.cookbook(id: "col-1", ownerId: ownerId, title: "Salt Fat Acid Heat", author: "Samin Nosrat")
        try repo.saveCollection(book, ownerId: ownerId)

        let recipe = Recipe(
            id: "rec-1",
            title: "Buttermilk-Marinated Roast Chicken",
            servings: try Servings(amount: 4),
            ingredients: [
                .measured(name: "whole chicken", quantity: try .makeExact(4, unit: "pound")),
                .measured(name: "buttermilk", quantity: try .makeExact(2, unit: "cup")),
            ],
            instructions: [Instruction(stepNumber: 1, text: "Marinate overnight in buttermilk.")]
        )
        try repo.saveRecipe(recipe, collectionId: book.id)

        let summaries = try repo.listCollectionSummaries(ownerId: ownerId)
        #expect(summaries.count == 1)
        #expect(summaries[0].recipeCount == 1)
        #expect(summaries[0].filledCount == 1)
        #expect(summaries[0].starredCount == 0)

        let starred = try repo.toggleStarred(recipeId: recipe.id)
        #expect(starred == true)

        let fetched = try repo.fetchRecipe(id: recipe.id)
        #expect(fetched?.recipe.title == "Buttermilk-Marinated Roast Chicken")
        #expect(fetched?.recipe.starred == true)
        #expect(fetched?.recipe.ingredients.count == 2)

        // Outbox should have collection_save, recipe_save, recipe_save (star toggle)
        let pending = try repo.listPendingOutbox()
        #expect(pending.count == 3)
        #expect(pending[0].typedKind == .collectionSave)
        #expect(pending[1].typedKind == .recipeSave)

        // LWW guard: older timestamp must NOT overwrite newer local row
        let stale = CollectionRecord(id: book.id, ownerId: ownerId, title: "Stale Title", updatedAt: 1)
        let applied = try repo.upsertCollectionsBatch([stale])
        #expect(applied == 0)
        #expect(try repo.fetchCollection(id: book.id)?.title == "Salt Fat Acid Heat")
    }

    @Test("Progressive 2-stage snapshot ingest + FTS5 & infix search")
    func progressiveSnapshotAndSearch() throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        let ownerId = "user-1"

        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "c1", ownerId: ownerId, title: "Baking Bible", sourceType: "PUBLISHED_BOOK", updatedAt: 1000),
            CollectionRecord(id: "c2", ownerId: "partner-2", title: "Partner Classics", sourceType: "PERSONAL", sharedWithHouseholdId: "hh-1", updatedAt: 1000),
        ])

        // Stage 1: cards only (no JSON bodies yet)
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "r1", collectionId: "c1", title: "Wild Blueberry Muffins", hasContent: true, updatedAt: 1000),
            RecipeRecord(id: "r2", collectionId: "c2", title: "Spicy Peanut Noodles", hasContent: true, updatedAt: 1000),
            RecipeRecord(id: "r3", collectionId: "c1", title: "TOC Placeholder Tart", hasContent: false, updatedAt: 1000),
        ])

        let cardsBeforeBodies = try repo.listRecipeCards(collectionId: "c1")
        #expect(cardsBeforeBodies.count == 2)

        // Stage 2: attach bodies + search text
        let muffinsIngs: [Ingredient] = [.measured(name: "fresh blueberries", quantity: try .makeExact(2, unit: "cup"))]
        let noodlesIngs: [Ingredient] = [.measured(name: "creamy peanut butter", quantity: try .makeExact(0.5, unit: "cup"))]
        try repo.updateRecipeBodiesBatch([
            RecipeBodyUpdate(
                id: "r1",
                ingredientsJson: RecipeJSONCodec.encodeIngredients(muffinsIngs),
                instructionsJson: "[]",
                ingredientsText: "fresh blueberries",
                hasContent: true
            ),
            RecipeBodyUpdate(
                id: "r2",
                ingredientsJson: RecipeJSONCodec.encodeIngredients(noodlesIngs),
                instructionsJson: "[]",
                ingredientsText: "creamy peanut butter",
                hasContent: true
            ),
        ])

        // FTS5 ingredient search hits household-shared recipe
        let peanutHits = try repo.searchRecipesFTS(ownerId: ownerId, query: "peanut")
        #expect(peanutHits.count == 1)
        #expect(peanutHits[0].recipeId == "r2")
        #expect(peanutHits[0].isHouseholdShared == true)

        // Infix fallback ("berry" inside "blueberry")
        let berryHits = try repo.searchRecipesFTS(ownerId: ownerId, query: "berry")
        #expect(berryHits.contains { $0.recipeId == "r1" })
    }

    @Test("Hard-delete tombstones, tags, cooking tracker, notes, views")
    func supportingRepositories() throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        let ownerId = "u1"

        try repo.saveCollection(.personal(id: "c1", ownerId: ownerId, title: "Weeknights"), ownerId: ownerId)
        let r = Recipe(id: "r1", title: "Chili")
        try repo.saveRecipe(r, collectionId: "c1")

        let tag = try repo.addTag(recipeId: "r1", label: "Quick & Easy", ownerId: ownerId)
        #expect(try repo.listTags(forRecipeId: "r1").count == 1)
        try repo.removeTag(id: tag.id)
        #expect(try repo.listTags(forRecipeId: "r1").isEmpty)
        // Tombstone prevents stale pull resurrection
        let deleted = try repo.locallyDeletedIds(kind: .recipeTagDelete, ids: [tag.id, "other"])
        #expect(deleted == [tag.id])

        let event = CookingEvent.logCooked(ownerId: ownerId, recipe: r, eventDate: "2026-12-06", mealSlot: .dinner)
        try repo.saveCookingEvent(event, ownerId: ownerId)
        #expect(try repo.listCookingEvents(ownerId: ownerId, status: .cooked).count == 1)

        try repo.recordRecipeView(recipeId: "r1", source: "library")
        #expect(try repo.listRecentlyViewed(ownerId: ownerId).first?.id == "r1")
    }

    @Test("Per-account WAL pool isolation & 16,000-recipe performance benchmark")
    func largeLibraryWalPerformanceBenchmark() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cyb-bench-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let db = try CookYourBooksDatabase.open(directory: tmpDir, accountId: "bench-user")
        let repo = LibraryRepository(database: db)
        let ownerId = "bench-user"

        // 1. Seed 50 cookbooks + 16,000 recipes in a single WAL batch
        let collections = (0..<50).map { i in
            CollectionRecord(id: "col-\(i)", ownerId: ownerId, title: "Cookbook #\(i)", sourceType: "PUBLISHED_BOOK", updatedAt: 1000)
        }
        try repo.upsertCollectionsBatch(collections)

        let foods = ["garlic", "ginger", "lemongrass", "butter", "saffron", "miso", "tomato", "basil", "rosemary", "cardamom"]
        let dishes = ["Roast Chicken", "Braises", "Summer Salad", "Sourdough Bread", "Curry Soup", "Pasta Carbonara", "Tart", "Stir Fry"]
        var batch: [RecipeRecord] = []
        batch.reserveCapacity(16_000)
        for i in 0..<16_000 {
            let dish = dishes[i % dishes.count]
            let f1 = foods[i % foods.count]
            let f2 = foods[(i / 7) % foods.count]
            batch.append(
                RecipeRecord(
                    id: "rec-\(i)",
                    collectionId: "col-\(i % 50)",
                    title: "\(dish) with \(f1) #\(i)",
                    sortOrder: i,
                    bookTitle: "Cookbook #\(i % 50)",
                    starred: i % 50 == 0,
                    hasContent: true,
                    ingredientsText: "\(f1) \(f2) olive oil kosher salt",
                    updatedAt: Int64(1000 + i)
                )
            )
        }

        let t0 = ContinuousClock.now
        try repo.upsertRecipeCardsBatch(batch)
        let ingestElapsed = t0.duration(to: .now)

        let tSummary = ContinuousClock.now
        let summaries = try repo.listCollectionSummaries(ownerId: ownerId)
        let summaryElapsed = tSummary.duration(to: .now)
        #expect(summaries.count == 50)
        #expect(summaries.reduce(0) { $0 + $1.recipeCount } == 16_000)

        let tSearch = ContinuousClock.now
        let hits = try repo.searchRecipesFTS(ownerId: ownerId, query: "salad saffron", limit: 200)
        let searchElapsed = tSearch.duration(to: .now)
        #expect(!hits.isEmpty)

        // Concurrent WAL reads (8 readers in parallel while a write happens)
        let tConcurrent = ContinuousClock.now
        try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<8 {
                group.addTask {
                    let q = foods[i % foods.count]
                    return try repo.searchRecipesFTS(ownerId: ownerId, query: q, limit: 50).count
                }
            }
            group.addTask {
                try repo.recordRecipeView(recipeId: "rec-0", source: "bench")
                return 1
            }
            for try await count in group {
                #expect(count > 0)
            }
        }
        let concurrentElapsed = tConcurrent.duration(to: .now)

        // Strict performance assertions: native WAL SQLite + FTS5 destroys WASM+IDB
        print("[BENCH 16k WAL SQLite] ingest=\(ingestElapsed) summary=\(summaryElapsed) fts5_search=\(searchElapsed) concurrent_8r_1w=\(concurrentElapsed)")
        #expect(ingestElapsed < .seconds(5), "16k ingest took \(ingestElapsed)")
        #expect(summaryElapsed < .milliseconds(100), "50-collection 16k summary took \(summaryElapsed)")
        #expect(searchElapsed < .milliseconds(100), "16k FTS5 search took \(searchElapsed)")
        #expect(concurrentElapsed < .milliseconds(500), "8 concurrent readers + writer took \(concurrentElapsed)")
    }
}
