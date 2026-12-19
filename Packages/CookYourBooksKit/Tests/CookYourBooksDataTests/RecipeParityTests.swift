import CookYourBooksData
import CookYourBooksDomain
import Foundation
import Testing

@Suite("Recipe parity: adaptation lineage + ingredient cross-reference links")
struct RecipeParityTests {
    private let me = "u1"

    private func makeRepo() throws -> LibraryRepository {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        try repo.saveCollection(.personal(id: "c1", ownerId: me, title: "Book"), ownerId: me)
        try repo.saveCollection(.personal(id: "c2", ownerId: me, title: "Other"), ownerId: me)
        return repo
    }

    private func ing(_ id: String, _ name: String, linked: String? = nil, source: LinkSource? = nil) -> Ingredient {
        .vague(id: id, name: name, linkedRecipeId: linked, linkSource: source)
    }

    private func step() -> Instruction {
        Instruction(id: UUID().uuidString, stepNumber: 1, text: "Cook.")
    }

    // MARK: Lineage

    @Test("listChildAdaptations returns live, visible children title-ordered across collections")
    func childAdaptations() throws {
        let repo = try makeRepo()
        try repo.saveRecipe(Recipe(id: "p", title: "Chili"), collectionId: "c1")
        try repo.saveRecipe(Recipe(id: "a2", title: "Vegan chili", parentRecipeId: "p"), collectionId: "c1")
        try repo.saveRecipe(Recipe(id: "a1", title: "chili (adaptation)", parentRecipeId: "p"), collectionId: "c2")
        try repo.saveRecipe(Recipe(id: "gone", title: "Deleted kid", parentRecipeId: "p"), collectionId: "c1")
        try repo.deleteRecipe(id: "gone")
        try repo.saveRecipe(Recipe(id: "other", title: "Unrelated"), collectionId: "c1")

        // A co-member's adaptation in a household-shared collection is readable…
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "hc", ownerId: "partner", title: "Partner", sourceType: "PERSONAL", sharedWithHouseholdId: "hh", updatedAt: 1000),
            // …but a stranger's (non-shared) collection is not.
            CollectionRecord(id: "xc", ownerId: "stranger", title: "Stranger", sourceType: "PERSONAL", updatedAt: 1000),
        ])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "h1", collectionId: "hc", title: "Partner chili", parentRecipeId: "p", hasContent: true, updatedAt: 1000),
            RecipeRecord(id: "x1", collectionId: "xc", title: "Stranger chili", parentRecipeId: "p", hasContent: true, updatedAt: 1000),
        ])

        let kids = try repo.listChildAdaptations(parentRecipeId: "p", ownerId: me, householdId: "hh")
        #expect(kids.map(\.id) == ["a1", "h1", "a2"])
        #expect(kids.first?.collectionId == "c2")
        #expect(try repo.listChildAdaptations(parentRecipeId: "other", ownerId: me).isEmpty)
    }

    @Test("fetchLineageEntry resolves a readable parent and hides deleted ones")
    func parentLookup() throws {
        let repo = try makeRepo()
        try repo.saveRecipe(Recipe(id: "p", title: "Base", ingredients: [ing("i", "salt")]), collectionId: "c1")
        let parent = try #require(try repo.fetchLineageEntry(recipeId: "p", ownerId: me))
        #expect(parent.title == "Base")
        #expect(parent.collectionId == "c1")
        #expect(parent.hasContent)
        try repo.deleteRecipe(id: "p")
        #expect(try repo.fetchLineageEntry(recipeId: "p", ownerId: me) == nil)
        #expect(try repo.fetchLineageEntry(recipeId: "missing", ownerId: me) == nil)
    }

    // MARK: Links

    @Test("resolve auto-links unlinked ingredients to same-collection recipes and flags placeholders")
    func autoLinkAndPlaceholder() throws {
        let repo = try makeRepo()
        try repo.saveRecipe(Recipe(id: "sauce", title: "Tomato Sauce", instructions: [step()]), collectionId: "c1")
        // Placeholder (TOC stub, no body content).
        try repo.saveRecipe(Recipe(id: "stock", title: "Chicken Stock"), collectionId: "c1")
        // Same title in a different collection never links (same-collection only).
        try repo.saveRecipe(Recipe(id: "pesto-other", title: "Pesto", instructions: [step()]), collectionId: "c2")
        let host = Recipe(id: "host", title: "Lasagna", ingredients: [
            ing("i1", "Tomato sauce"),
            ing("i2", "2 cups chicken stock"),
            ing("i3", "pesto"),
            ing("i4", "tomato sauce", source: .dismissed),
        ])
        try repo.saveRecipe(host, collectionId: "c1")

        let res = try repo.resolveRecipeIngredientLinks(recipe: host, collectionId: "c1", ownerId: me)
        #expect(res.target(for: "i1")?.recipeId == "sauce")
        #expect(res.target(for: "i1")?.isPlaceholder == false)
        #expect(res.target(for: "i1")?.title == "Tomato Sauce")
        #expect(res.target(for: "i2")?.recipeId == "stock")
        #expect(res.target(for: "i2")?.isPlaceholder == true)
        #expect(res.target(for: "i3") == nil)
        #expect(res.target(for: "i4") == nil)
        #expect(res.autoLinkedIngredientIds == ["i1", "i2"])
        #expect(res.deadLinkIngredientIds.isEmpty)
        let linked = Dictionary(uniqueKeysWithValues: res.recipe.ingredients.map { ($0.id, $0) })
        #expect(linked["i1"]?.linkSource == .auto)
        #expect(linked["i4"]?.linkedRecipeId == nil)
        #expect(linked["i4"]?.linkSource == .dismissed)
        // Display-only: nothing persisted.
        let stored = try #require(try repo.fetchRecipe(id: "host")).recipe
        #expect(stored.ingredients.allSatisfy { $0.linkedRecipeId == nil })
    }

    @Test("resolve drops dead links, keeps manual intent, and re-resolves dead auto links")
    func deadLinks() throws {
        let repo = try makeRepo()
        try repo.saveRecipe(Recipe(id: "dough", title: "Pizza Dough", instructions: [step()]), collectionId: "c1")
        try repo.saveRecipe(Recipe(id: "old", title: "Old Dough"), collectionId: "c1")
        try repo.deleteRecipe(id: "old")
        try repo.saveRecipe(Recipe(id: "elsewhere", title: "Crust", instructions: [step()]), collectionId: "c2")
        let host = Recipe(id: "host", title: "Margherita", ingredients: [
            ing("a", "pizza dough", linked: "old", source: .auto),
            ing("m", "pizza dough", linked: "old", source: .manual),
            ing("x", "anything", linked: "nope", source: nil),
            // Manual cross-collection link to a live recipe stays.
            ing("c", "crust", linked: "elsewhere", source: .manual),
        ])
        try repo.saveRecipe(host, collectionId: "c1")

        let res = try repo.resolveRecipeIngredientLinks(recipe: host, collectionId: "c1", ownerId: me)
        #expect(res.deadLinkIngredientIds == ["a", "m", "x"])
        #expect(res.target(for: "a")?.recipeId == "dough")
        #expect(res.target(for: "m") == nil)
        #expect(res.target(for: "x") == nil)
        #expect(res.target(for: "c")?.recipeId == "elsewhere")
        #expect(res.target(for: "c")?.collectionId == "c2")
        let byId = Dictionary(uniqueKeysWithValues: res.recipe.ingredients.map { ($0.id, $0) })
        #expect(byId["m"]?.linkedRecipeId == nil)
        #expect(byId["m"]?.linkSource == .manual)
        #expect(byId["x"]?.linkedRecipeId == nil)
    }

    @Test("resolve treats links into unreadable collections as dead")
    func unreadableTarget() throws {
        let repo = try makeRepo()
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "xc", ownerId: "stranger", title: "Stranger", sourceType: "PERSONAL", updatedAt: 1000),
        ])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "x1", collectionId: "xc", title: "Secret", hasContent: true, updatedAt: 1000),
        ])
        let host = Recipe(id: "host", title: "Host", ingredients: [ing("i", "secret", linked: "x1", source: .manual)])
        let res = try repo.resolveRecipeIngredientLinks(recipe: host, collectionId: "c1", ownerId: me)
        #expect(res.target(for: "i") == nil)
        #expect(res.deadLinkIngredientIds == ["i"])
    }

    @Test("applyIngredientLinks mirrors web applyLinksToRecipe (re-resolves auto, preserves manual/dismissed)")
    func saveTimeLinking() throws {
        let repo = try makeRepo()
        try repo.saveRecipe(Recipe(id: "aioli", title: "Garlic Aioli", instructions: [step()]), collectionId: "c1")
        let host = Recipe(id: "host", title: "Fries", ingredients: [
            ing("n", "garlic aioli"),
            ing("stale", "ketchup", linked: "aioli", source: .auto),
            ing("m", "garlic aioli", linked: "custom", source: .manual),
            ing("d", "garlic aioli", source: .dismissed),
        ])
        let out = try repo.applyIngredientLinks(to: host, collectionId: "c1", ownerId: me)
        let byId = Dictionary(uniqueKeysWithValues: out.ingredients.map { ($0.id, $0) })
        #expect(byId["n"]?.linkedRecipeId == "aioli")
        #expect(byId["n"]?.linkSource == .auto)
        #expect(byId["stale"]?.linkedRecipeId == nil)
        #expect(byId["stale"]?.linkSource == nil)
        #expect(byId["m"]?.linkedRecipeId == "custom")
        #expect(byId["d"]?.linkedRecipeId == nil)
        #expect(byId["d"]?.linkSource == .dismissed)
        #expect(out.id == host.id && out.title == host.title)

        // Nothing auto-managed → identity.
        let manualOnly = Recipe(id: "h2", title: "X", ingredients: [ing("m", "garlic aioli", source: .manual)])
        #expect(try repo.applyIngredientLinks(to: manualOnly, collectionId: "c1", ownerId: me) == manualOnly)
        // Self-title never links to itself.
        let selfRef = Recipe(id: "aioli", title: "Garlic Aioli", ingredients: [ing("s", "garlic aioli")])
        #expect(try repo.applyIngredientLinks(to: selfRef, collectionId: "c1", ownerId: me).ingredients[0].linkedRecipeId == nil)
    }

    @Test("isCoverPathReferenced detects copies sharing a cover object")
    func coverReferenced() throws {
        let repo = try makeRepo()
        try repo.saveRecipe(Recipe(id: "a", title: "A", coverImagePath: "u1/recipes/a.jpg"), collectionId: "c1")
        #expect(try repo.isCoverPathReferenced("u1/recipes/a.jpg", excludingRecipeId: "a") == false)
        try repo.saveRecipe(Recipe(id: "b", title: "A copy", coverImagePath: "u1/recipes/a.jpg"), collectionId: "c2")
        #expect(try repo.isCoverPathReferenced("u1/recipes/a.jpg", excludingRecipeId: "a"))
        try repo.deleteRecipe(id: "b")
        #expect(try repo.isCoverPathReferenced("u1/recipes/a.jpg", excludingRecipeId: "a") == false)
    }

    // MARK: Household visibility (regression: Codex review #4)

    /// A cached collection shared by a household the viewer is no longer in
    /// ("old"), one shared by the viewer's active household ("hh"), plus a
    /// stranger's collection.
    private func makeHouseholdRepo() throws -> LibraryRepository {
        let repo = try makeRepo()
        try repo.saveRecipe(Recipe(id: "p", title: "Chili"), collectionId: "c1")
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "hc", ownerId: "partner", title: "Partner", sourceType: "PERSONAL", sharedWithHouseholdId: "hh", updatedAt: 1000),
            CollectionRecord(id: "oc", ownerId: "ex", title: "Old household", sourceType: "PERSONAL", sharedWithHouseholdId: "old", updatedAt: 1000),
            CollectionRecord(id: "xc", ownerId: "stranger", title: "Stranger", sourceType: "PERSONAL", updatedAt: 1000),
        ])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "h1", collectionId: "hc", title: "Partner Sauce", parentRecipeId: "p", hasContent: true, updatedAt: 1000),
            RecipeRecord(id: "o1", collectionId: "oc", title: "Old Sauce", parentRecipeId: "p", hasContent: true, updatedAt: 1000),
            RecipeRecord(id: "o2", collectionId: "oc", title: "Old Gravy", hasContent: true, updatedAt: 1000),
            RecipeRecord(id: "x1", collectionId: "xc", title: "Stranger Gravy", hasContent: true, updatedAt: 1000),
        ])
        return repo
    }

    @Test("lineage never admits stale rows from a previous household")
    func lineageHouseholdScoped() throws {
        let repo = try makeHouseholdRepo()
        // No active household: only own content.
        #expect(try repo.listChildAdaptations(parentRecipeId: "p", ownerId: me).isEmpty)
        #expect(try repo.fetchLineageEntry(recipeId: "h1", ownerId: me) == nil)
        #expect(try repo.fetchLineageEntry(recipeId: "o1", ownerId: me) == nil)
        // Active household "hh": its content, never "old"'s.
        #expect(try repo.listChildAdaptations(parentRecipeId: "p", ownerId: me, householdId: "hh").map(\.id) == ["h1"])
        #expect(try repo.fetchLineageEntry(recipeId: "h1", ownerId: me, householdId: "hh")?.title == "Partner Sauce")
        #expect(try repo.fetchLineageEntry(recipeId: "o1", ownerId: me, householdId: "hh") == nil)
        #expect(try repo.fetchLineageEntry(recipeId: "x1", ownerId: me, householdId: "hh") == nil)
    }

    @Test("ingredient links never resolve against inaccessible cached collections")
    func linksHouseholdScoped() throws {
        let repo = try makeHouseholdRepo()
        let host = Recipe(id: "host", title: "Host", ingredients: [
            ing("a", "anything", linked: "o2", source: .manual),
            ing("b", "anything", linked: "h1", source: .manual),
        ])
        let noHousehold = try repo.resolveRecipeIngredientLinks(recipe: host, collectionId: "c1", ownerId: me)
        #expect(noHousehold.targets.isEmpty)
        #expect(noHousehold.deadLinkIngredientIds == ["a", "b"])
        let active = try repo.resolveRecipeIngredientLinks(recipe: host, collectionId: "c1", ownerId: me, householdId: "hh")
        #expect(active.target(for: "a") == nil)
        #expect(active.target(for: "b")?.recipeId == "h1")

        // Title-index auto-linking inside a stale household collection exposes nothing.
        let inOld = Recipe(id: "host2", title: "Host", ingredients: [ing("g", "old gravy")])
        let stale = try repo.resolveRecipeIngredientLinks(recipe: inOld, collectionId: "oc", ownerId: me, householdId: "hh")
        #expect(stale.targets.isEmpty)
        #expect(stale.autoLinkedIngredientIds.isEmpty)
        // …and the same for a stranger's collection and for save-time linking.
        let inStranger = Recipe(id: "host3", title: "Host", ingredients: [ing("g", "stranger gravy")])
        #expect(try repo.resolveRecipeIngredientLinks(recipe: inStranger, collectionId: "xc", ownerId: me).targets.isEmpty)
        #expect(try repo.applyIngredientLinks(to: inOld, collectionId: "oc", ownerId: me, householdId: "hh") == inOld)
        #expect(try repo.applyIngredientLinks(to: inStranger, collectionId: "xc", ownerId: me) == inStranger)
        // Active household collection still auto-links.
        let inShared = Recipe(id: "host4", title: "Host", ingredients: [ing("s", "partner sauce")])
        #expect(try repo.resolveRecipeIngredientLinks(recipe: inShared, collectionId: "hc", ownerId: me, householdId: "hh")
            .target(for: "s")?.recipeId == "h1")
        #expect(try repo.resolveRecipeIngredientLinks(recipe: inShared, collectionId: "hc", ownerId: me).targets.isEmpty)
    }
}
