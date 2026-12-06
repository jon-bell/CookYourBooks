import CookYourBooksDomain
import Foundation
import Testing

@Suite("CookYourBooksDomain Tests")
struct DomainTests {
    @Test("Unit lookup and canonicalization")
    func unitCanonicalization() {
        #expect(Units.canonicalName("CUP") == "cup")
        #expect(Units.canonicalName("tbsp") == "tablespoon")
        #expect(Units.canonicalName("WHOLE") == "piece")
        #expect(Units.canonicalName("kg") == "kilogram")
        #expect(Units.canonicalName("cloves") == "cloves") // unknown round-trips
        #expect(Units.find("tsp")?.name == "teaspoon")
        #expect(Units.find("fl oz")?.name == "fluid ounce")
    }

    @Test("Quantity validation, scaling, formatting, and JSON wire contract")
    func quantityOperations() throws {
        let q1 = try Quantity.makeFractional(whole: 1, numerator: 1, denominator: 2, unit: "cup")
        #expect(q1.numericValue == 1.5)
        #expect(q1.formatted == "1 1/2 cup")

        let doubled = try q1.scaled(by: 2)
        #expect(doubled.formatted == "3 cup")

        let qRange = try Quantity.makeRange(min: 2, max: 3, unit: "tablespoon")
        #expect(qRange.formatted == "2–3 tablespoon")
        #expect(try qRange.scaled(by: 2).formatted == "4–6 tablespoon")

        // Wire contract JSON check
        let encoded = try JSONEncoder().encode(q1)
        let dict = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        #expect(dict?["type"] as? String == "FRACTIONAL")
        #expect(dict?["whole"] as? Int == 1)
        #expect(dict?["numerator"] as? Int == 1)
        #expect(dict?["denominator"] as? Int == 2)
        #expect(dict?["unit"] as? String == "cup")

        let decoded = try JSONDecoder().decode(Quantity.self, from: encoded)
        #expect(decoded == q1)
    }

    @Test("Servings formatting & irregular plurals")
    func servingsFormatting() throws {
        #expect(try Servings(amount: 1).formatted == "1 serving")
        #expect(try Servings(amount: 4).formatted == "4 servings")
        #expect(try Servings(amount: 1, description: "loaves").formatted == "1 loaf")
        #expect(try Servings(amount: 2, description: "loaf").formatted == "2 loaves")
        #expect(try Servings(amount: 1, description: "people", amountMax: 4).formatted == "1–4 people")
        #expect(try Servings(amount: 1, description: "people").formatted == "1 person")
    }

    @Test("Layered ConversionRegistry priority, inversion, and one-hop")
    func conversionRegistry() throws {
        let houseFlour = try ConversionRule(
            fromUnit: "cup",
            toUnit: "gram",
            factor: 125,
            ingredientName: "flour",
            priority: .house
        )
        let globalFlour = try ConversionRule(
            fromUnit: "cup",
            toUnit: "gram",
            factor: 120,
            ingredientName: "flour",
            priority: .global
        )
        let registry = ConversionRegistry.standard.withRules([globalFlour, houseFlour])

        // HOUSE beats GLOBAL
        #expect(registry.findFactor(from: "cup", to: "gram", ingredientName: "flour") == 125)
        // Auto-inversion preserves HOUSE priority
        let inv = registry.findFactor(from: "gram", to: "cup", ingredientName: "flour")!
        #expect(abs(inv - (1.0 / 125.0)) < 1e-9)
        // One-hop standard: pint -> cup -> milliliter
        let pintToMl = registry.findFactor(from: "pint", to: "milliliter")!
        #expect(abs(pintToMl - 473.176) < 0.01)
    }

    @Test("Recipe JSONB wire contract round-trip & tolerant decode")
    func recipeJsonWireContract() throws {
        let flourId = "11111111-1111-1111-1111-111111111111"
        let saltId = "22222222-2222-2222-2222-222222222222"
        let recipe = Recipe(
            id: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
            title: "Sourdough Boule",
            servings: try Servings(amount: 1, description: "loaf"),
            ingredients: [
                .measured(
                    id: flourId,
                    name: "bread flour",
                    quantity: try .makeExact(500, unit: "gram"),
                    preparation: "sifted",
                    linkedRecipeId: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb",
                    linkSource: .manual
                ),
                .vague(id: saltId, name: "sea salt", description: "to taste"),
            ],
            instructions: [
                Instruction(
                    id: "33333333-3333-3333-3333-333333333333",
                    stepNumber: 1,
                    text: "Bake at 450°F for 20 minutes.",
                    ingredientRefs: [IngredientRef(ingredientId: flourId, quantity: try .makeExact(250, unit: "gram"))],
                    temperature: Temperature(value: 450, unit: .fahrenheit),
                    subInstructions: ["Preheat Dutch oven"],
                    simplifiedSteps: [SimplifiedStep(text: "Bake covered", durationSec: 1200)]
                ),
            ]
        )

        let ingJson = RecipeJSONCodec.encodeIngredients(recipe.ingredients)
        let instJson = RecipeJSONCodec.encodeInstructions(recipe.instructions)

        // Exact camelCase keys matching packages/db/src/recipeJson.ts
        #expect(ingJson.contains("\"linkedRecipeId\""))
        #expect(ingJson.contains("\"linkSource\":\"manual\""))
        #expect(instJson.contains("\"stepNumber\":1"))
        #expect(instJson.contains("\"ingredientRefs\""))
        #expect(instJson.contains("\"simplifiedSteps\""))

        #expect(RecipeJSONCodec.decodeIngredients(from: ingJson) == recipe.ingredients)
        #expect(RecipeJSONCodec.decodeInstructions(from: instJson) == recipe.instructions)
        // Malformed JSON never throws
        #expect(RecipeJSONCodec.decodeIngredients(from: "not json").isEmpty)
        #expect(RecipeJSONCodec.decodeInstructions(from: nil).isEmpty)
    }

    @Test("Recipe scale, convert, adapt, and shopping list")
    func recipeTransformations() throws {
        let ing1 = Ingredient.measured(name: "flour", quantity: try .makeExact(2, unit: "cup"))
        let ing2 = Ingredient.vague(name: "salt", description: "to taste")
        let step1 = Instruction(stepNumber: 1, text: "Mix flour and salt", ingredientRefs: [IngredientRef(ingredientId: ing1.id)])
        let base = Recipe(
            title: "Flatbread",
            servings: try Servings(amount: 4),
            ingredients: [ing1, ing2],
            instructions: [step1],
            bookTitle: "Everyday Bread",
            starred: true
        )

        let scaled = try base.scaled(by: 2)
        #expect(scaled.ingredients[0].quantity?.numericValue == 4)
        #expect(scaled.servings?.amount == 8)
        #expect(scaled.starred == true)

        let adapted = base.adapted()
        #expect(adapted.id != base.id)
        #expect(adapted.parentRecipeId == base.id)
        #expect(adapted.starred == false)
        #expect(adapted.bookTitle == "Everyday Bread")
        #expect(adapted.ingredients[0].id != base.ingredients[0].id)
        #expect(adapted.instructions[0].ingredientRefs[0].ingredientId == adapted.ingredients[0].id)

        let list = ShoppingList.build(from: [base, scaled])
        #expect(list.measured.count == 1)
        #expect(list.measured[0].quantityText == "6 cup")
        #expect(list.measured[0].aggregated == true)
        #expect(list.uncountable.count == 1)
        #expect(list.uncountable[0].name == "salt")
    }

    @Test("Plain-text recipe parser & markdown export")
    func parsingAndExport() {
        let raw = """
        Garlic Butter Pasta
        Serves 4 people

        Ingredients:
        - 1 lb spaghetti
        - 3 cloves garlic, minced
        - salt to taste

        Instructions:
        1. Boil pasta until al dente.
        2. Toss with garlic butter.
        """
        let draft = RecipeTextParser.parse(raw)
        #expect(draft.title == "Garlic Butter Pasta")
        #expect(draft.servings?.amount == 4)
        #expect(draft.ingredients.count == 3)
        #expect(draft.ingredients[0].quantity?.unit == "pound")
        #expect(draft.ingredients[1].preparation == "minced")
        #expect(draft.ingredients[2].type == .vague)
        #expect(draft.instructions.count == 2)

        let md = MarkdownExporter.export(draft.toRecipe())
        #expect(md.contains("# Garlic Butter Pasta"))
        #expect(md.contains("1. Boil pasta until al dente."))
    }

    @Test("Embedding text determinism & SHA-256")
    func embeddingModelHash() {
        let recipe = Recipe(
            title: "Roast Chicken",
            ingredients: [.vague(name: "chicken", preparation: "spatchcocked")],
            bookTitle: "Salt Fat Acid Heat"
        )
        let text = EmbeddingModel.buildRecipeEmbedText(recipe)
        #expect(text == "Title: Roast Chicken\nCookbook: Salt Fat Acid Heat\nIngredients: chicken (spatchcocked)")
        let hash = EmbeddingModel.sha256Hex(text)
        #expect(hash.count == 64)
        #expect(hash == EmbeddingModel.sha256Hex(text))
    }

    @Test("Nutrition math & ingredient links")
    func nutritionAndLinks() {
        let grams = NutritionMath.quantityToGrams(
            amount: 2,
            unit: "cup",
            ingredientName: "unbleached all-purpose flour",
            context: NutritionConversionContext(
                densityRules: [
                    DensityRule(fromUnit: "cup", factor: 120, ingredientName: "flour"),
                    DensityRule(fromUnit: "cup", factor: 125, ingredientName: "all-purpose flour"),
                ]
            )
        )
        #expect(grams?.grams == 250)
        #expect(grams?.source == .density)

        let index = RecipeLinks.buildTitleIndex([
            CollectionTitleEntry(recipeId: "r-crust", title: "Double Almond Crust", hasContent: true),
            CollectionTitleEntry(recipeId: "r-pie", title: "Almond Cream Pie", hasContent: true),
        ])
        let match = RecipeLinks.resolveIngredientLink(
            ingredientName: "Double Almond Crust (see page 44)",
            hostRecipeId: "r-pie",
            hostTitle: "Almond Cream Pie",
            index: index
        )
        #expect(match?.recipeId == "r-crust")
        #expect(match?.isPlaceholder == false)
    }

    @Test("Tag normalization & cooking event transitions")
    func tagsAndCookingEvents() throws {
        let tag = try RecipeTag(recipeId: "r1", label: "  Weeknight   Dinner ")
        #expect(tag.label == "weeknight dinner")

        let recipe = Recipe(id: "r1", title: "Tacos")
        let planned = CookingEvent.plan(recipeId: "r1", eventDate: "2026-12-06", mealSlot: .dinner)
        #expect(planned.status == .planned)
        let cooked = planned.markedCooked(snapshot: .of(recipe))
        #expect(cooked.status == .cooked)
        #expect(cooked.recipeSnapshot?.title == "Tacos")
    }
}
