import CookYourBooksDomain
import Foundation
import Testing

@Suite("Multicook Domain & Engine Tests")
struct MulticookTests {
    @Test("Session immutable recipe add, scale, progress toggle, and remove")
    func sessionLifecycle() {
        var s = MulticookSession.create(title: "Dessert Night", recipeIds: ["r1"])
        #expect(s.status == .active)
        #expect(s.recipes.count == 1)

        s = s.addingRecipe("r2", scaleFactor: 2.0)
        #expect(s.recipes.count == 2)
        #expect(s.recipes[1].colorIndex != s.recipes[0].colorIndex)

        s = s.updatingRecipe("r1", scaleFactor: 1.5, unitSystem: .some(.metric))
        #expect(s.recipes[0].scaleFactor == 1.5)
        #expect(s.recipes[0].unitSystem == .metric)

        s = s.togglingProgress(.step, key: "r2:step-1")
        #expect(s.progressState.completedStepKeys == ["r2:step-1"])

        s = s.removingRecipe("r2")
        #expect(s.recipes.count == 1)
        #expect(s.progressState.completedStepKeys.isEmpty)
    }

    @Test("Consolidates shared sugar across units, counts mixing bowls, and detects oven conflict")
    func overlayConsolidationAndConflicts() throws {
        let sugarA = Ingredient.measured(name: "granulated sugar", quantity: try .makeExact(1, unit: "cup"))
        let crisp = Recipe(
            id: "r-crisp",
            title: "Apple Crisp",
            ingredients: [sugarA],
            instructions: [
                Instruction(
                    stepNumber: 1,
                    text: "Preheat oven to 375°F.",
                    temperature: Temperature(value: 375, unit: .fahrenheit)
                ),
                Instruction(
                    stepNumber: 2,
                    text: "In a large bowl, toss apples. In a small bowl, mix oats and sugar.",
                    ingredientRefs: [IngredientRef(ingredientId: sugarA.id)]
                ),
                Instruction(stepNumber: 3, text: "Bake for 40 to 45 minutes."),
            ],
            equipment: ["9x13 baking dish"]
        )

        let sugarB = Ingredient.measured(name: "white sugar", quantity: try .makeExact(2, unit: "tablespoon"))
        let whipped = Recipe(
            id: "r-cream",
            title: "Whipped Cream",
            ingredients: [sugarB],
            instructions: [
                Instruction(
                    stepNumber: 1,
                    text: "In a large bowl, whisk cream and sugar for 3 minutes.",
                    ingredientRefs: [IngredientRef(ingredientId: sugarB.id)]
                ),
            ]
        )

        let roast = Recipe(
            id: "r-roast",
            title: "Roast Chicken",
            ingredients: [],
            instructions: [
                Instruction(
                    stepNumber: 1,
                    text: "Preheat oven to 425°F and roast for 55 minutes.",
                    temperature: Temperature(value: 425, unit: .fahrenheit)
                ),
            ]
        )

        let session = MulticookSession.create(recipeIds: [crisp.id, whipped.id, roast.id])
        let overlay = MulticookEngine.buildOverlay(
            entries: session.recipes,
            recipesById: [crisp.id: crisp, whipped.id: whipped, roast.id: roast]
        )

        #expect(overlay.sharedIngredientCount == 1)
        #expect(overlay.ingredients.first?.key == "sugar")
        #expect(overlay.ingredients.first?.isShared == true)
        #expect(overlay.ingredients.first?.contributions.count == 2)
        #expect(overlay.totalBowlCount == 3)
        #expect(overlay.conflicts.contains(where: { $0.kind == .ovenTempConflict }))
        #expect(overlay.timeline.first?.phase == .preheatAndPrep)
    }

    @Test("Preserves intra-recipe step order when ACTIVE_COOK precedes LONG_COOK")
    func preservesIntraRecipeStepDependencies() throws {
        let stew = Recipe(
            id: "r-stew",
            title: "Beef Stew",
            ingredients: [Ingredient.measured(name: "beef chuck", quantity: try .makeExact(2, unit: "pound"))],
            instructions: [
                Instruction(stepNumber: 1, text: "Sear and brown the beef in oil for 8 minutes."),
                Instruction(stepNumber: 2, text: "Pour in stock and simmer covered for 45 minutes until tender."),
                Instruction(stepNumber: 3, text: "Garnish with parsley and serve."),
            ]
        )
        let salad = Recipe(
            id: "r-salad",
            title: "Green Salad",
            ingredients: [Ingredient.measured(name: "lettuce", quantity: try .makeExact(1, unit: "head"))],
            instructions: [
                Instruction(stepNumber: 1, text: "Wash and tear lettuce in a large bowl."),
                Instruction(stepNumber: 2, text: "Toss with dressing and serve."),
            ]
        )

        let session = MulticookSession.create(recipeIds: [stew.id, salad.id])
        let overlay = MulticookEngine.buildOverlay(
            entries: session.recipes,
            recipesById: [stew.id: stew, salad.id: salad]
        )

        let stewSteps = overlay.timeline.filter { $0.recipeId == stew.id }.map(\.stepNumber)
        #expect(stewSteps == [1, 2, 3])
        let saladSteps = overlay.timeline.filter { $0.recipeId == salad.id }.map(\.stepNumber)
        #expect(saladSteps == [1, 2])
    }

    @Test("Reconciles calendar event links retaining multiple planned events and alreadyCooked")
    func reconcilesCalendarLinks() {
        let initial = MulticookSession(
            title: "Tuesday",
            status: .active,
            plannedDate: "2026-07-20",
            recipes: [MulticookRecipeEntry(recipeId: "r1", cookingEventId: "ev-old")]
        )
        #expect(initial.recipes[0].effectiveCookingEventIds == ["ev-old"])

        let reconciled = initial.reconcilingCalendarLinks([
            MulticookCalendarRecipeLink(recipeId: "r1", cookingEventIds: ["ev-breakfast", "ev-dinner"], alreadyCooked: false),
            MulticookCalendarRecipeLink(recipeId: "r2", cookingEventIds: [], alreadyCooked: true),
        ])
        #expect(reconciled.recipes.count == 2)
        #expect(reconciled.recipes[0].effectiveCookingEventIds == ["ev-breakfast", "ev-dinner"])
        #expect(reconciled.recipes[0].alreadyCooked == nil)
        #expect(reconciled.recipes[1].alreadyCooked == true)
        #expect(reconciled.recipes[1].effectiveCookingEventIds.isEmpty)
    }

    @Test("Canonical v2 fingerprint matches TypeScript and changes on content edits")
    func canonicalFingerprintMatchesTS() throws {
        let recipeA = Recipe(
            id: "fp-r1",
            title: "Simple Cake",
            ingredients: [
                Ingredient.measured(name: "sugar", quantity: try .makeExact(1, unit: "cup"), preparation: "sifted"),
            ],
            instructions: [
                Instruction(
                    stepNumber: 1,
                    text: "Bake at 350F for 30 minutes.",
                    temperature: Temperature(value: 350, unit: .fahrenheit)
                ),
            ],
            equipment: ["9-inch pan"]
        )
        let recipeEdited = Recipe(
            id: "fp-r1",
            title: "Simple Cake",
            ingredients: [
                Ingredient.measured(name: "sugar", quantity: try .makeExact(2, unit: "cup"), preparation: "sifted"),
            ],
            instructions: [
                Instruction(
                    stepNumber: 1,
                    text: "Bake at 350F for 30 minutes.",
                    temperature: Temperature(value: 350, unit: .fahrenheit)
                ),
            ],
            equipment: ["9-inch pan"]
        )

        let entries = [MulticookRecipeEntry(recipeId: "fp-r1", scaleFactor: 1.0, colorIndex: 0)]
        let fpBase = MulticookEngine.fingerprint(entries: entries, recipesById: [recipeA.id: recipeA])
        let fpEdited = MulticookEngine.fingerprint(entries: entries, recipesById: [recipeEdited.id: recipeEdited])

        #expect(fpBase == "v2:84b68652a7011248")
        #expect(fpEdited != fpBase)
    }
}
