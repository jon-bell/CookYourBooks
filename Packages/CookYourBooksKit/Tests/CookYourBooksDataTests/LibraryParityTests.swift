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

        let tags = try repo.listAllTagSummaries(ownerId: me, householdId: "hh")
        #expect(tags.map(\.normalized) == ["quick", "spicy", "comfort"])
        #expect(tags.map(\.recipeCount) == [2, 2, 1])
        #expect(tags.first?.id == "quick")
        #expect(try repo.listAllTagSummaries(ownerId: me).map(\.recipeCount) == [2, 1, 1])
        #expect(try repo.listRecipeCards(ownerId: me, tagNormalized: "spicy", householdId: "hh").map(\.id) == ["r1", "hr"])
        #expect(try repo.listRecipeCards(ownerId: me, tagNormalized: "spicy", householdId: "old-household").map(\.id) == ["r1"])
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
    @Test("Tag index groups legacy labels, excludes tombstones and matches special characters literally")
    func legacyTags() throws {
        let repo = try makeRepo()
        let owner = "owner"
        try repo.saveCollection(.personal(id: "live", ownerId: owner, title: "Live"), ownerId: owner)
        try repo.saveCollection(.personal(id: "deleted", ownerId: owner, title: "Deleted"), ownerId: owner)
        try repo.saveRecipe(Recipe(id: "a", title: "A"), collectionId: "live")
        try repo.saveRecipe(Recipe(id: "b", title: "B"), collectionId: "live")
        try repo.saveRecipe(Recipe(id: "c", title: "C"), collectionId: "deleted")
        try repo.deleteCollection(id: "deleted")
        let label = "Crème '%,_ (5)"
        try repo.applyPulledRecipeTags([
            RecipeTagRecord(id: "t1", ownerId: owner, recipeId: "a", label: "  CRÈME\t'%,_ (5)"),
            RecipeTagRecord(id: "t2", ownerId: owner, recipeId: "a", label: label),
            RecipeTagRecord(id: "t3", ownerId: owner, recipeId: "b", label: label),
            RecipeTagRecord(id: "t4", ownerId: owner, recipeId: "b", label: "removed", deleted: true),
            RecipeTagRecord(id: "t5", ownerId: owner, recipeId: "a", label: "  "),
            RecipeTagRecord(id: "t6", ownerId: owner, recipeId: "c", label: "private"),
            RecipeTagRecord(id: "t7", ownerId: "other", recipeId: "a", label: "old household", sharedWithHouseholdId: "old"),
        ])

        #expect(try repo.listAllTagSummaries(ownerId: owner, householdId: "active") == [
            TagSummary(normalized: "crème '%,_ (5)", label: "crème '%,_ (5)", recipeCount: 2),
        ])
        #expect(try repo.listRecipeCards(ownerId: owner, tagNormalized: label).map(\.id) == ["a", "b"])
        #expect(try repo.listRecipeCards(ownerId: owner, tagNormalized: "old household", householdId: "active").isEmpty)
    }

    @Test("A newly queued destination reaches the outbox before any save of its moved recipe")
    func moveToPendingDestination() throws {
        let repo = try makeRepo()
        let owner = "owner"
        try repo.saveCollection(.personal(id: "a", ownerId: owner, title: "A"), ownerId: owner)
        try repo.saveRecipe(Recipe(id: "r", title: "Searchable soup"), collectionId: "a")
        let tag = try repo.addTag(recipeId: "r", label: "test", ownerId: owner)
        try repo.saveCollection(.personal(id: "b", ownerId: owner, title: "B"), ownerId: owner)
        let before = try repo.listPendingOutbox()
        let originalSave = try #require(before.first { $0.entityId == "r" })
        let originalID = try #require(originalSave.id)
        let original = try #require(try repo.fetchRecipeRecord(id: "r"))

        try repo.moveRecipe(recipeId: "r", toCollectionId: "b", ownerId: owner)
        // An acknowledgement for a snapshot taken before the edit cannot eat
        // any of the reordered entries.
        try repo.markOutboxDone(id: originalID)
        let pending = try repo.listPendingOutbox()
        #expect(pending.map(\.entityId) == ["a", "b", "r", tag.id, "r"])
        #expect(pending.map(\.typedKind) == [.collectionSave, .collectionSave, .recipeSave, .recipeTagSave, .recipeSave])
        #expect(pending.last?.collectionId == "b")
        let updated = try #require(try repo.fetchRecipeRecord(id: "r"))
        #expect(updated.updatedAt >= original.updatedAt)
        #expect(updated.collectionId == "b")
        #expect(try repo.searchRecipesFTS(ownerId: owner, query: "searchable").map(\.collectionId) == ["b"])
        #expect(try repo.listRecipeCards(ownerId: owner, tagNormalized: "test").map(\.collectionId) == ["b"])
    }

    @Test("Deleting a moved recipe's old collection pushes the move before the cascade")
    func deleteAfterMove() throws {
        let repo = try makeRepo()
        let owner = "owner"
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "source", ownerId: owner, title: "Source", sourceType: "PERSONAL"),
            CollectionRecord(id: "target", ownerId: owner, title: "Target", sourceType: "PERSONAL"),
        ])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "moved", collectionId: "source", title: "Unloaded", hasContent: true),
        ])
        try repo.saveCollection(.personal(id: "source", ownerId: owner, title: "Rename"), ownerId: owner)
        try repo.moveRecipe(recipeId: "moved", toCollectionId: "target", ownerId: owner)
        try repo.deleteCollection(id: "source", ownerId: owner)

        let pending = try repo.listPendingOutbox()
        #expect(pending.map(\.typedKind) == [.recipeSave, .collectionDelete])
        #expect(pending.map(\.entityId) == ["moved", "source"])
        #expect(try repo.listRecipeCards(collectionId: "target").map(\.id) == ["moved"])
        #expect(try repo.fetchCollectionRecord(id: "source")?.deleted == true)
    }

    @Test("Deleting unsynced collections and recipes removes dependent saves and preserves cooking history")
    func unsyncedDeleteCascade() throws {
        let repo = try makeRepo()
        let owner = "owner"
        try repo.saveCollection(.personal(id: "old", ownerId: owner, title: "Old"), ownerId: owner)
        try repo.saveCollection(.personal(id: "kept", ownerId: owner, title: "Kept"), ownerId: owner)
        try repo.saveRecipe(Recipe(id: "parent", title: "Original"), collectionId: "old")
        try repo.saveRecipe(Recipe(id: "moving", title: "Adaptation", parentRecipeId: "parent"), collectionId: "old")
        _ = try repo.addTag(recipeId: "parent", label: "Removed", ownerId: owner)
        let keptTag = try repo.addTag(recipeId: "moving", label: "Kept", ownerId: owner)
        let note = CollectionNote(id: "note", collectionId: "old", ownerId: owner, body: "Delete with collection")
        try repo.saveCollectionNote(note, ownerId: owner)
        let event = CookingEvent(id: "event", ownerId: owner, recipeId: "parent", status: .cooked, eventDate: "2026-07-08")
        try repo.saveCookingEvent(event, ownerId: owner)
        try repo.moveRecipe(recipeId: "moving", toCollectionId: "kept", ownerId: owner)
        try repo.deleteCollection(id: "old", ownerId: owner)

        let queue = try repo.listPendingOutbox()
        #expect(queue.map(\.entityId) == ["kept", "moving", keptTag.id, "event", "moving", "old"])
        #expect(try repo.listCollectionNotes(collectionId: "old").isEmpty)
        #expect(try repo.fetchRecipeRecord(id: "moving")?.parentRecipeId == nil)
        let events = try repo.listCookingEvents(ownerId: owner)
        #expect(events.map(\.id) == ["event"])
        #expect(events.first?.recipeId == nil)
        #expect(try repo.listRecipeCards(ownerId: owner, tagNormalized: "kept").map(\.id) == ["moving"])

        try repo.deleteRecipe(id: "moving", ownerId: owner)
        #expect(try repo.listPendingOutbox().map(\.typedKind) == [.collectionSave, .cookingEventSave, .collectionDelete, .recipeDelete])
        #expect(try repo.listAllTagSummaries(ownerId: owner).isEmpty)
    }

    @Test("Metadata-only moves preserve unloaded body state and reject cross-owner destinations")
    func moveUnloadedCard() throws {
        let repo = try makeRepo()
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "a", ownerId: "owner", title: "A", sourceType: "PERSONAL"),
            CollectionRecord(id: "b", ownerId: "owner", title: "B", sourceType: "PERSONAL"),
            CollectionRecord(id: "foreign", ownerId: "different", title: "Foreign", sourceType: "PERSONAL"),
        ])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "r", collectionId: "a", title: "Card", hasContent: true, updatedAt: 1),
        ])
        #expect(throws: LibraryParityError.collectionNotWritable) {
            try repo.moveRecipe(recipeId: "r", toCollectionId: "foreign")
        }
        #expect(try repo.countPendingOutbox() == 0)
        try repo.moveRecipe(recipeId: "r", toCollectionId: "b", ownerId: "owner")
        let record = try #require(try repo.fetchRecipeRecord(id: "r"))
        #expect(record.collectionId == "b")
        #expect(record.updatedAt > 1)
        #expect(!record.isBodyLoaded && record.hasContent)
        #expect(try repo.listPendingOutbox().map(\.typedKind) == [.recipeSave])
    }

    @Test("TOC seeding rejects missing, deleted and read-only collections")
    func seedTocGuards() throws {
        let repo = try makeRepo()
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "shared", ownerId: "partner", title: "Shared", sourceType: "PUBLISHED_BOOK", sharedWithHouseholdId: "household"),
            CollectionRecord(id: "deleted", ownerId: "owner", title: "Deleted", sourceType: "PUBLISHED_BOOK", deleted: true),
        ])
        #expect(throws: LibraryParityError.collectionNotFound) {
            try repo.seedPlaceholderRecipes(collectionId: "missing", entries: [("Orphan", 12)])
        }
        #expect(throws: LibraryParityError.collectionNotFound) {
            try repo.seedPlaceholderRecipes(collectionId: "deleted", entries: [("Orphan", 12)])
        }
        #expect(throws: LibraryRepositoryError.readOnlyHouseholdContent) {
            try repo.seedPlaceholderRecipes(collectionId: "shared", entries: [("Read-only", 12)])
        }
        #expect(try repo.countPendingOutbox() == 0)
        #expect(try repo.listRecipeCards(collectionId: "shared").isEmpty)
    }

    @Test("Creating a cookbook enqueues only one collection plus valid ordered TOC rows")
    func atomicCookbookCreation() throws {
        let repo = try makeRepo()
        let collection = RecipeCollection.cookbook(id: "book", ownerId: "owner", title: "Book")
        let entries: [(String, Int?)] = [("  Soup ", 10), (" ", nil), ("Soup", 14), ("Sauce", nil)]
        try repo.createCollectionWithToc(collection, ownerId: "owner", entries: entries)
        let cards = try repo.listRecipeCards(collectionId: collection.id)
        #expect(cards.map(\.title) == ["Soup", "Soup", "Sauce"])
        #expect(cards.map(\.sortOrder) == [0, 1, 2])
        #expect(cards.map(\.parsedPageNumbers) == [[10], [14], []])
        #expect(cards.allSatisfy { $0.isPlaceholder && $0.bookTitle == nil })
        let pending = try repo.listPendingOutbox()
        #expect(pending.map(\.typedKind) == [.collectionSave, .recipeSave, .recipeSave, .recipeSave])
        #expect(pending.dropFirst().map(\.collectionId) == ["book", "book", "book"])
        #expect(throws: (any Error).self) {
            try repo.createCollectionWithToc(collection, ownerId: "owner", entries: entries)
        }
        #expect(try repo.listPendingOutbox() == pending)
        #expect(try repo.listRecipeCards(collectionId: collection.id).map(\.id) == cards.map(\.id))
    }

    @Test("Visibility acknowledgements preserve metadata and never enqueue a second publish")
    func mirrorVisibility() throws {
        let repo = try makeRepo()
        try repo.saveCollection(.personal(id: "book", ownerId: "owner", title: "Local title"), ownerId: "owner")
        #expect(try repo.hasPendingCollectionWrite(id: "book"))
        try repo.markOutboxDone(ids: repo.listPendingOutbox().compactMap(\.id))
        #expect(try !repo.hasPendingCollectionWrite(id: "book"))
        let prior = try #require(try repo.fetchCollectionRecord(id: "book"))
        try repo.mirrorCollectionVisibility(id: "book", ownerId: "owner", isPublic: true, updatedAt: prior.updatedAt + 1)
        let updated = try #require(try repo.fetchCollectionRecord(id: "book"))
        #expect(updated.isPublic && updated.title == "Local title")
        #expect(updated.updatedAt == prior.updatedAt + 1)
        #expect(try repo.countPendingOutbox() == 0)
        #expect(throws: LibraryParityError.collectionNotWritable) {
            try repo.mirrorCollectionVisibility(id: "book", ownerId: "other", isPublic: false, updatedAt: 2)
        }
    }

    @Test("History applies visibility and deletion filters before its result limit")
    func visibleHistory() throws {
        let repo = try makeRepo()
        try repo.saveCollection(.personal(id: "mine", ownerId: "owner", title: "Mine"), ownerId: "owner")
        try repo.saveRecipe(Recipe(id: "own", title: "Own"), collectionId: "mine")
        try repo.saveRecipe(Recipe(id: "gone", title: "Gone"), collectionId: "mine")
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "old", ownerId: "other", title: "Old", sourceType: "PERSONAL", sharedWithHouseholdId: "old"),
            CollectionRecord(id: "current", ownerId: "partner", title: "Partner", sourceType: "PERSONAL", sharedWithHouseholdId: "current"),
        ])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "stale", collectionId: "old", title: "Stale"),
            RecipeRecord(id: "partner", collectionId: "current", title: "Partner"),
        ])
        for recipe in ["own", "partner", "gone", "stale"] {
            try repo.recordRecipeView(recipeId: recipe)
        }
        try repo.deleteRecipe(id: "gone")
        #expect(try repo.visibleCollectionIDs(ownerId: "owner", householdId: "current") == ["mine", "current"])
        #expect(try repo.listVisibleRecentlyViewed(ownerId: "owner", householdId: nil, limit: 1).map(\.id) == ["own"])
        let visible = try repo.listVisibleRecentlyViewed(ownerId: "owner", householdId: "current")
        #expect(Set(visible.map(\.id)) == ["own", "partner"])
    }

    @Test("Library observation emits for tag-only updates")
    func observeTagChanges() async throws {
        let repo = try makeRepo()
        try repo.saveCollection(.personal(id: "book", ownerId: "owner", title: "Book"), ownerId: "owner")
        try repo.saveRecipe(Recipe(id: "r", title: "Recipe"), collectionId: "book")
        var changes = repo.observeLibraryChanges().makeAsyncIterator()
        _ = try await changes.next()
        _ = try repo.addTag(recipeId: "r", label: "new", ownerId: "owner")
        let event: Void? = try await changes.next()
        #expect(event != nil)
        #expect(try repo.listAllTagSummaries(ownerId: "owner").map(\.label) == ["new"])
    }

    // MARK: - Browse parity

    private func cooked(_ id: String, recipe: String?, date: String, owner: String = "me",
                        status: String = "COOKED", household: String? = nil, deleted: Bool = false) -> CookingEventRecord {
        CookingEventRecord(id: id, ownerId: owner, recipeId: recipe, status: status, eventDate: date,
                           sharedWithHouseholdId: household, updatedAt: 1000, deleted: deleted)
    }

    @Test("lastMadeByRecipe / lastMadeByCollection keep the newest COOKED date per visible recipe")
    func lastMade() throws {
        let repo = try makeRepo()
        try repo.saveCollection(.personal(id: "a", ownerId: "me", title: "A"), ownerId: "me")
        try repo.saveCollection(.personal(id: "b", ownerId: "me", title: "B"), ownerId: "me")
        try repo.saveRecipe(Recipe(id: "r1", title: "One"), collectionId: "a")
        try repo.saveRecipe(Recipe(id: "r2", title: "Two"), collectionId: "a")
        try repo.saveRecipe(Recipe(id: "r3", title: "Three"), collectionId: "b")
        _ = try repo.applyPulledCookingEvents([
            cooked("e1", recipe: "r1", date: "2026-01-05"),
            cooked("e2", recipe: "r1", date: "2026-03-01"),
            cooked("e3", recipe: "r1", date: "2026-12-31", status: "PLANNED"),
            cooked("e4", recipe: "r2", date: "2026-02-10"),
            cooked("e5", recipe: "r3", date: "2026-04-01", deleted: true),
            cooked("e6", recipe: "r3", date: "2026-02-01", owner: "partner", household: "hh"),
            cooked("e7", recipe: "r3", date: "2026-05-01", owner: "stranger"),
            cooked("e8", recipe: nil, date: "2026-06-01"),
        ])

        #expect(try repo.lastMadeByRecipe(ownerId: "me") == ["r1": "2026-03-01", "r2": "2026-02-10"])
        #expect(try repo.lastMadeByRecipe(ownerId: "me", householdId: "hh")["r3"] == "2026-02-01")
        #expect(try repo.lastMadeByCollection(ownerId: "me", householdId: "hh") == ["a": "2026-03-01", "b": "2026-02-01"])

        // A deleted recipe no longer contributes to its collection.
        try repo.deleteRecipe(id: "r1")
        #expect(try repo.lastMadeByCollection(ownerId: "me")["a"] == "2026-02-10")

        struct Item { let id: String; let title: String }
        let sorted = RecentlyMadeOrder.sorted(
            [Item(id: "x", title: "Zed"), Item(id: "r2", title: "Two"), Item(id: "y", title: "Alpha"), Item(id: "r1", title: "One")],
            lastMade: ["r1": "2026-03-01", "r2": "2026-02-10"],
            id: \.id, title: \.title
        )
        #expect(sorted.map(\.id) == ["r1", "r2", "y", "x"])
    }

    @Test("searchCollectionRecipeIds matches title or ingredient name, literally and case-insensitively")
    func collectionIngredientSearch() throws {
        let repo = try makeRepo()
        try repo.saveCollection(.personal(id: "c", ownerId: "me", title: "C"), ownerId: "me")
        try repo.saveCollection(.personal(id: "other", ownerId: "me", title: "Other"), ownerId: "me")
        try repo.saveRecipe(Recipe(
            id: "chicken", title: "Roast Chicken",
            ingredients: [.measured(name: "Buttermilk", quantity: try .makeExact(2, unit: "cup"))]
        ), collectionId: "c")
        try repo.saveRecipe(Recipe(
            id: "pancakes", title: "Pancakes",
            ingredients: [.measured(name: "buttermilk", quantity: try .makeExact(1, unit: "cup"))]
        ), collectionId: "c")
        try repo.saveRecipe(Recipe(id: "creme", title: "Crème Brûlée 100%"), collectionId: "c")
        try repo.saveRecipe(Recipe(
            id: "elsewhere", title: "Buttermilk Biscuits",
            ingredients: [.measured(name: "buttermilk", quantity: try .makeExact(1, unit: "cup"))]
        ), collectionId: "other")

        #expect(try repo.searchCollectionRecipeIds(collectionId: "c", query: "  BUTTERMILK ") == ["chicken", "pancakes"])
        #expect(try repo.searchCollectionRecipeIds(collectionId: "c", query: "chick") == ["chicken"])
        #expect(try repo.searchCollectionRecipeIds(collectionId: "c", query: "CRÈME") == ["creme"])
        #expect(try repo.searchCollectionRecipeIds(collectionId: "c", query: "100%") == ["creme"])
        #expect(try repo.searchCollectionRecipeIds(collectionId: "c", query: "%").count == 1)
        #expect(try repo.searchCollectionRecipeIds(collectionId: "c", query: "").count == 3)
        try repo.deleteRecipe(id: "pancakes")
        #expect(try repo.searchCollectionRecipeIds(collectionId: "c", query: "buttermilk") == ["chicken"])
    }

    @Test("listGalleryRecipes orders by local views, honours visibility, placeholders and favorites")
    func gallery() throws {
        let repo = try makeRepo()
        try repo.saveCollection(.cookbook(id: "book", ownerId: "me", title: "Salt Fat", author: "Samin"), ownerId: "me")
        try repo.saveRecipe(Recipe(
            id: "full-a", title: "Apple Pie",
            ingredients: [.measured(name: "apple", quantity: try .makeExact(3, unit: "whole"))]
        ), collectionId: "book")
        try repo.saveRecipe(Recipe(
            id: "full-b", title: "Bread",
            ingredients: [.measured(name: "flour", quantity: try .makeExact(3, unit: "cup"))]
        ), collectionId: "book")
        try repo.saveRecipe(Recipe(
            id: "full-c", title: "Cake",
            ingredients: [.measured(name: "sugar", quantity: try .makeExact(1, unit: "cup"))]
        ), collectionId: "book")
        try repo.saveRecipe(Recipe(id: "toc", title: "Placeholder"), collectionId: "book")
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "shared", ownerId: "partner", title: "Partner", sourceType: "PERSONAL", sharedWithHouseholdId: "hh", updatedAt: 1),
        ])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "partner-r", collectionId: "shared", title: "Partner Pho", hasContent: true, updatedAt: 1),
        ])
        for id in ["full-c", "full-c", "full-b"] { try repo.recordRecipeView(recipeId: id) }
        _ = try repo.toggleStarred(recipeId: "full-a")

        let all = try repo.listGalleryRecipes(ownerId: "me")
        #expect(all.map(\.id) == ["full-c", "full-b", "full-a"])
        #expect(all.first?.viewCount == 2)
        #expect(all.first?.collectionAuthor == "Samin")
        #expect(all.last?.lastViewedAt == nil)
        #expect(all.last?.card.starred == true)

        #expect(try repo.listGalleryRecipes(ownerId: "me", householdId: "hh").map(\.id).contains("partner-r"))
        #expect(try repo.listGalleryRecipes(ownerId: "me", hasContentOnly: false).map(\.id).contains("toc"))
        #expect(try repo.listGalleryRecipes(ownerId: "me", starredOnly: true).map(\.id) == ["full-a"])
    }

    @Test("CollectionGrouping stably partitions empty collections to the bottom")
    func collectionGroupingEmptyLast() throws {
        let repo = try makeRepo()
        let me = "u1"
        try repo.saveCollection(.cookbook(id: "empty-a", ownerId: me, title: "Alpha Empty"), ownerId: me)
        try repo.saveCollection(.cookbook(id: "full-b", ownerId: me, title: "Bravo Populated"), ownerId: me)
        try repo.saveCollection(.cookbook(id: "empty-c", ownerId: me, title: "Charlie Empty"), ownerId: me)
        try repo.saveCollection(.cookbook(id: "toc-d", ownerId: me, title: "Delta TOC Only"), ownerId: me)
        try repo.saveRecipe(
            Recipe(id: "r1", title: "Soup", ingredients: [.vague(name: "salt")]),
            collectionId: "full-b"
        )
        // A TOC-only book still has recipeCount == 1 (not empty).
        try repo.saveRecipe(Recipe(id: "r2", title: "Placeholder"), collectionId: "toc-d")

        let summaries = try repo.listCollectionSummaries(ownerId: me)
        // Native SQL order is alphabetical by title.
        #expect(summaries.map(\.id) == ["empty-a", "full-b", "empty-c", "toc-d"])

        let partitioned = CollectionGrouping.partitionEmptyLast(summaries)
        #expect(partitioned.nonEmpty.map(\.id) == ["full-b", "toc-d"])
        #expect(partitioned.empty.map(\.id) == ["empty-a", "empty-c"])

        let combined = CollectionGrouping.emptyLast(summaries)
        #expect(combined.map(\.id) == ["full-b", "toc-d", "empty-a", "empty-c"])
    }

    @Test("renameRecipes updates titles safely without clobbering unloaded bodies, content, covers, or tags")
    func renameRecipesPreservesDataAndUnloadedBodies() throws {
        let repo = try makeRepo()
        let me = "u1"
        try repo.saveCollection(.cookbook(id: "book", ownerId: me, title: "Book"), ownerId: me)
        try repo.saveCollection(.cookbook(id: "other", ownerId: me, title: "Other"), ownerId: me)

        // 1. Full recipe with ingredients, instructions, cover, starred, and tag.
        let fullRecipe = Recipe(
            id: "r-full",
            title: "ROAST CHICKEN.",
            ingredients: [.measured(name: "chicken", quantity: try .makeExact(1, unit: "whole"))],
            instructions: [Instruction(stepNumber: 1, text: "Roast until golden.")],
            starred: true,
            coverImagePath: "u1/r-full.jpg"
        )
        try repo.saveRecipe(fullRecipe, collectionId: "book")
        _ = try repo.addTag(recipeId: "r-full", label: "dinner", ownerId: me)

        // 2. Progressive-snapshot card whose body hasn't arrived yet (isBodyLoaded == false, hasContent == true).
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(
                id: "r-card",
                collectionId: "book",
                title: "PAN-SEARED SALMON",
                starred: true,
                coverImagePath: "u1/r-card.jpg",
                hasContent: true,
                ingredients: nil,
                instructions: nil,
                updatedAt: 1000
            ),
        ])

        // 3. Recipe in another collection (must be ignored when renaming in "book").
        try repo.saveRecipe(Recipe(id: "r-other", title: "OTHER SOUP"), collectionId: "other")

        let beforeOutbox = try repo.countPendingOutbox()
        let count = try repo.renameRecipes(
            collectionId: "book",
            renames: [
                (recipeId: "r-full", title: "Roast Chicken"),
                (recipeId: "r-card", title: "Pan-Seared Salmon"),
                (recipeId: "r-other", title: "Should Not Change"),
                (recipeId: "r-full", title: "   "),
            ],
            ownerId: me
        )
        #expect(count == 2)

        // Full recipe kept its ingredients, instructions, cover, starred, and tags.
        let loadedFull = try #require(try repo.fetchRecipe(id: "r-full")?.recipe)
        #expect(loadedFull.title == "Roast Chicken")
        #expect(loadedFull.ingredients.count == 1)
        #expect(loadedFull.instructions.count == 1)
        #expect(loadedFull.coverImagePath == "u1/r-full.jpg")
        #expect(loadedFull.starred == true)
        #expect(try repo.listTags(forRecipeId: "r-full").map(\.label) == ["dinner"])

        // Progressive card kept isBodyLoaded == false and hasContent == true (never clobbered to []).
        let cardRec = try #require(try repo.fetchRecipeRecord(id: "r-card"))
        #expect(cardRec.title == "Pan-Seared Salmon")
        #expect(cardRec.isBodyLoaded == false)
        #expect(cardRec.hasContent == true)
        #expect(cardRec.coverImagePath == "u1/r-card.jpg")
        #expect(cardRec.starred == true)

        // Other collection's recipe was not touched.
        #expect(try repo.fetchRecipe(id: "r-other")?.recipe.title == "OTHER SOUP")

        // Outbox enqueued recipe_save for the two renamed rows.
        let outbox = try repo.listPendingOutbox()
        #expect(outbox.count == beforeOutbox + 2)
        let newEntries = outbox.suffix(2)
        #expect(newEntries.map(\.entityId) == ["r-full", "r-card"])
        #expect(newEntries.allSatisfy { $0.typedKind == .recipeSave && $0.collectionId == "book" })

        // FTS5 search indexes the updated title.
        let hits = try repo.searchRecipesFTS(ownerId: me, query: "Pan-Seared")
        #expect(hits.map(\.recipeId).contains("r-card"))

        // Refuses household-shared / non-owned collections.
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "hc", ownerId: "partner", title: "Partner", sourceType: "PERSONAL", sharedWithHouseholdId: "hh", updatedAt: 1000),
        ])
        #expect(throws: LibraryRepositoryError.readOnlyHouseholdContent) {
            try repo.renameRecipes(collectionId: "hc", renames: [(recipeId: "r-full", title: "Nope")], ownerId: me)
        }
        #expect(throws: LibraryParityError.collectionNotWritable) {
            try repo.renameRecipes(collectionId: "book", renames: [(recipeId: "r-full", title: "Nope")], ownerId: "stranger")
        }
    }
}

