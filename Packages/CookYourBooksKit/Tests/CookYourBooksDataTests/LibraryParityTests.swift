import CookYourBooksData
import CookYourBooksDomain
import Foundation
import Testing

@Suite("Library parity: tags, move, notes, TOC seeding")
struct LibraryParityTests {
    private func makeRepo() throws -> LibraryRepository {
        LibraryRepository(database: try CookYourBooksDatabase.inMemory())
    }

    @Test("listAllTagSummaries counts distinct visible recipes, ordered by count desc then label")
    func tagSummaries() throws {
        let repo = try makeRepo()
        let me = "u1"
        try repo.saveCollection(.personal(id: "c1", ownerId: me, title: "Weeknights"), ownerId: me)
        try repo.saveRecipe(Recipe(id: "r1", title: "Chili"), collectionId: "c1")
        try repo.saveRecipe(Recipe(id: "r2", title: "Tacos"), collectionId: "c1")
        try repo.saveRecipe(Recipe(id: "r3", title: "Soup"), collectionId: "c1")

        _ = try repo.addTag(recipeId: "r1", label: "Quick", ownerId: me)
        _ = try repo.addTag(recipeId: "r2", label: "  quick ", ownerId: me)
        _ = try repo.addTag(recipeId: "r1", label: "Spicy", ownerId: me)
        _ = try repo.addTag(recipeId: "r3", label: "Comfort", ownerId: me)

        // Household co-member content is visible…
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "hc", ownerId: "partner", title: "Partner", sourceType: "PERSONAL", sharedWithHouseholdId: "hh", updatedAt: 1000),
        ])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "hr", collectionId: "hc", title: "Partner Pho", hasContent: true, updatedAt: 1000),
        ])
        try repo.applyPulledRecipeTags([
            RecipeTagRecord(id: "ht", ownerId: "partner", recipeId: "hr", label: "spicy", sharedWithHouseholdId: "hh", updatedAt: 1000),
        ])

        // …but a tag on a deleted recipe is not.
        try repo.saveRecipe(Recipe(id: "gone", title: "Gone"), collectionId: "c1")
        _ = try repo.addTag(recipeId: "gone", label: "comfort", ownerId: me)
        try repo.deleteRecipe(id: "gone")

        let tags = try repo.listAllTagSummaries(ownerId: me)
        #expect(tags.map(\.normalized) == ["quick", "spicy", "comfort"])
        #expect(tags.map(\.recipeCount) == [2, 2, 1])
        #expect(tags.first?.id == "quick")
    }

    @Test("listRecipeCards(ownerId:tagNormalized:) normalizes input and respects visibility")
    func recipeCardsByTag() throws {
        let repo = try makeRepo()
        let me = "u1"
        try repo.saveCollection(.personal(id: "c1", ownerId: me, title: "Mine"), ownerId: me)
        try repo.saveRecipe(Recipe(id: "r1", title: "Zucchini Bread"), collectionId: "c1")
        try repo.saveRecipe(Recipe(id: "r2", title: "Apple Cake"), collectionId: "c1")
        try repo.saveRecipe(Recipe(id: "r3", title: "Salad"), collectionId: "c1")
        _ = try repo.addTag(recipeId: "r1", label: "Baking Day", ownerId: me)
        _ = try repo.addTag(recipeId: "r2", label: "baking day", ownerId: me)
        _ = try repo.addTag(recipeId: "r3", label: "fresh", ownerId: me)

        // A stranger's (non-shared) collection must never leak.
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "x", ownerId: "stranger", title: "Theirs", sourceType: "PERSONAL", updatedAt: 1000),
        ])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "xr", collectionId: "x", title: "Secret Bread", hasContent: true, updatedAt: 1000),
        ])
        try repo.applyPulledRecipeTags([
            RecipeTagRecord(id: "xt", ownerId: "stranger", recipeId: "xr", label: "baking day", updatedAt: 1000),
        ])

        let cards = try repo.listRecipeCards(ownerId: me, tagNormalized: "  BAKING   day ")
        #expect(cards.map(\.id) == ["r2", "r1"])
        #expect(cards.first?.collectionTitle == "Mine")
        #expect(try repo.listRecipeCards(ownerId: me, tagNormalized: "   ").isEmpty)
    }

    @Test("moveRecipe re-parents atomically, appends to the end, and enqueues recipe_save")
    func moveRecipe() throws {
        let repo = try makeRepo()
        let me = "u1"
        try repo.saveCollection(.personal(id: "a", ownerId: me, title: "A"), ownerId: me)
        try repo.saveCollection(.personal(id: "b", ownerId: me, title: "B"), ownerId: me)
        try repo.saveRecipe(Recipe(id: "r1", title: "Moving"), collectionId: "a")
        try repo.saveRecipe(Recipe(id: "r2", title: "Resident 1"), collectionId: "b")
        try repo.saveRecipe(Recipe(id: "r3", title: "Resident 2"), collectionId: "b")
        let before = try repo.countPendingOutbox()

        try repo.moveRecipe(recipeId: "r1", toCollectionId: "b")

        #expect(try repo.listRecipeCards(collectionId: "a").isEmpty)
        let bCards = try repo.listRecipeCards(collectionId: "b")
        #expect(bCards.map(\.id) == ["r2", "r3", "r1"])
        #expect(bCards.last?.sortOrder == 2)

        let pending = try repo.listPendingOutbox()
        #expect(pending.count == before + 1)
        #expect(pending.last?.typedKind == .recipeSave)
        #expect(pending.last?.entityId == "r1")
        #expect(pending.last?.collectionId == "b")

        // No-op when already there; errors on missing targets.
        try repo.moveRecipe(recipeId: "r1", toCollectionId: "b")
        #expect(try repo.countPendingOutbox() == before + 1)
        #expect(throws: LibraryParityError.collectionNotFound) {
            try repo.moveRecipe(recipeId: "r1", toCollectionId: "nope")
        }
        #expect(throws: LibraryParityError.recipeNotFound) {
            try repo.moveRecipe(recipeId: "nope", toCollectionId: "a")
        }
    }

    @Test("moveRecipe refuses household-shared (read-only) collections on either side")
    func moveRecipeHouseholdGuard() throws {
        let repo = try makeRepo()
        let me = "u1"
        try repo.saveCollection(.personal(id: "mine", ownerId: me, title: "Mine"), ownerId: me)
        try repo.saveRecipe(Recipe(id: "r1", title: "Mine"), collectionId: "mine")
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "hc", ownerId: "partner", title: "Partner", sourceType: "PERSONAL", sharedWithHouseholdId: "hh", updatedAt: 1000),
        ])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "hr", collectionId: "hc", title: "Theirs", hasContent: true, updatedAt: 1000),
        ])

        #expect(throws: LibraryRepositoryError.readOnlyHouseholdContent) {
            try repo.moveRecipe(recipeId: "r1", toCollectionId: "hc")
        }
        #expect(throws: LibraryRepositoryError.readOnlyHouseholdContent) {
            try repo.moveRecipe(recipeId: "hr", toCollectionId: "mine")
        }
        #expect(try repo.listRecipeCards(collectionId: "mine").map(\.id) == ["r1"])
    }

    @Test("Collection note create / edit / delete round-trips through the outbox")
    func collectionNoteCrud() throws {
        let repo = try makeRepo()
        let me = "u1"
        try repo.saveCollection(.cookbook(id: "c1", ownerId: me, title: "Book"), ownerId: me)

        let note = CollectionNote(id: "n1", collectionId: "c1", ownerId: me, title: "Oven runs hot", body: "Drop 15°F")
        try repo.saveCollectionNote(note, ownerId: me)
        #expect(try repo.listCollectionNotes(collectionId: "c1").map(\.title) == ["Oven runs hot"])

        let edited = CollectionNote(id: "n1", collectionId: "c1", ownerId: me, title: "Oven runs hot", body: "Drop 25°F")
        try repo.saveCollectionNote(edited, ownerId: me)
        let notes = try repo.listCollectionNotes(collectionId: "c1")
        #expect(notes.count == 1)
        #expect(notes.first?.body == "Drop 25°F")

        try repo.deleteCollectionNote(id: "n1")
        #expect(try repo.listCollectionNotes(collectionId: "c1").isEmpty)
        #expect(try repo.locallyDeletedIds(kind: .collectionNoteDelete, ids: ["n1"]) == ["n1"])

        let kinds = try repo.listPendingOutbox().compactMap(\.typedKind)
        #expect(kinds.filter { $0 == .collectionNoteSave }.count == 2)
        #expect(kinds.last == .collectionNoteDelete)
    }

    @Test("seedPlaceholderRecipes appends TOC placeholders after existing recipes")
    func seedToc() throws {
        let repo = try makeRepo()
        let me = "u1"
        try repo.saveCollection(.cookbook(id: "c1", ownerId: me, title: "Book"), ownerId: me)
        try repo.saveRecipe(Recipe(id: "r0", title: "Existing"), collectionId: "c1")

        let written = try repo.seedPlaceholderRecipes(
            collectionId: "c1",
            entries: [("Roast Chicken", 42), ("  ", nil), ("Salsa Verde", nil)]
        )
        #expect(written == 2)
        let cards = try repo.listRecipeCards(collectionId: "c1")
        #expect(cards.map(\.title) == ["Existing", "Roast Chicken", "Salsa Verde"])
        #expect(cards[1].isPlaceholder)
        #expect(cards[1].parsedPageNumbers == [42])
    }
}
