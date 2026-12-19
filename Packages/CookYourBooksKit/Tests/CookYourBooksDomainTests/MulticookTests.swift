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
}
