import CookYourBooksDomain
import CookYourBooksSync
import Foundation
import Testing

/// Records every request; routes by URL path.
private actor NutritionMockTransport: HTTPTransport {
    private let route: @Sendable (HTTPRequest) -> HTTPResponse
    private(set) var requests: [HTTPRequest] = []

    init(route: @escaping @Sendable (HTTPRequest) -> HTTPResponse) {
        self.route = route
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        return route(request)
    }
}

private func jsonResponse(_ obj: Any, status: Int = 200) -> HTTPResponse {
    HTTPResponse(
        statusCode: status,
        body: (try? JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed])) ?? Data()
    )
}

private func client(_ transport: any HTTPTransport, userId: String = "user-1") -> SupabaseClient {
    SupabaseClient(
        config: SupabaseConfig(url: URL(string: "https://example.supabase.co")!, anonKey: "anon"),
        transport: transport,
        session: AuthSession(
            accessToken: "header.e30.sig",
            refreshToken: "r",
            expiresAt: Date().addingTimeInterval(3600),
            userId: userId
        )
    )
}

private func bodyObject(_ req: HTTPRequest) -> [String: Any] {
    guard let body = req.body else { return [:] }
    return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
}

private struct DelayedNutritionTransport: HTTPTransport {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await Task.sleep(for: .seconds(30))
        return jsonResponse([])
    }
}

private actor SigningOutShoppingTransport: HTTPTransport {
    private var client: SupabaseClient?

    func signOutDuringNextRequest(_ client: SupabaseClient) {
        self.client = client
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let client = self.client
        self.client = nil
        await client?.setSession(nil)
        return jsonResponse([])
    }
}

private func queryValue(_ name: String, in req: HTTPRequest) -> String? {
    URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == name })?.value
}

private func butterHit() -> [String: Any] { [
    "source": "USDA_FDC",
    "source_id": "173410",
    "description": "Butter, salted",
    "brand": NSNull(),
    "calories_kcal": 717,
    "protein_g": 0.85,
    "fat_g": "81.11",
    "saturated_fat_g": 51.4,
    "carbs_g": 0.06,
    "sugar_g": 0.06,
    "fiber_g": 0,
    "sodium_mg": 643,
    "portions": [["unit": "tbsp", "grams": 14.2], ["unit": "bad"]],
] }

@Suite("Nutrition API")
struct NutritionAPITests {
    @Test func searchHitsAreDecodedAndRequestMatchesEdgeFunctionContract() async throws {
        let transport = NutritionMockTransport { req in
            #expect(req.url.path == "/functions/v1/nutrition/search")
            return jsonResponse(["hits": [butterHit()]])
        }
        let hits = try await client(transport).nutritionSearch(query: "  butter ", limit: 5, includeBranded: true)
        #expect(hits.count == 1)
        let fact = try #require(hits.first)
        #expect(fact.source == .usdaFdc)
        #expect(fact.sourceId == "173410")
        #expect(fact.caloriesKcal == 717)
        #expect(fact.fatG == 81.11) // numeric-as-string tolerated
        #expect(fact.brand == nil)
        #expect(fact.portions == [NutritionPortion(unit: "tbsp", grams: 14.2)])

        let req = try #require(await transport.requests.first)
        #expect(req.method == "POST")
        #expect(req.headers["Authorization"] == "Bearer header.e30.sig")
        let body = bodyObject(req)
        #expect(body["q"] as? String == "butter")
        #expect(body["limit"] as? Int == 5)
        #expect(body["include_branded"] as? Bool == true)
    }

    @Test func emptyQueryNeverHitsTheNetwork() async throws {
        let transport = NutritionMockTransport { _ in jsonResponse([:]) }
        let c = client(transport)
        #expect(try await c.nutritionSearch(query: "   ").isEmpty)
        #expect(try await c.searchNutritionFoods(query: "").isEmpty)
        #expect(await transport.requests.isEmpty)
    }

    @Test func searchNutritionFoodsRPCPayload() async throws {
        let transport = NutritionMockTransport { _ in jsonResponse([butterHit()]) }
        let hits = try await client(transport).searchNutritionFoods(query: "garlic cloves, minced", limit: 7, genericOnly: false)
        #expect(hits.map(\.sourceId) == ["173410"])
        let req = try #require(await transport.requests.first)
        #expect(req.url.path == "/rest/v1/rpc/search_nutrition_foods")
        let body = bodyObject(req)
        #expect(body["p_query"] as? String == "garlic cloves, minced")
        #expect(body["p_limit"] as? Int == 7)
        #expect(body["p_generic_only"] as? Bool == false)
    }

    @Test func mappingUpsertTargetsOwnerAndConflictKey() async throws {
        let transport = NutritionMockTransport { _ in HTTPResponse(statusCode: 201) }
        try await client(transport, userId: "owner-9").saveIngredientNutritionMapping(
            ingredientKey: "unsalted butter",
            source: .usdaFdc,
            sourceId: "173430",
            customGramsPerUnit: ["cup": 227]
        )
        let req = try #require(await transport.requests.first)
        #expect(req.method == "POST")
        #expect(req.url.path == "/rest/v1/ingredient_nutrition_mappings")
        #expect(req.url.query?.contains("on_conflict=owner_id,ingredient_key") == true)
        #expect(req.headers["Prefer"]?.contains("resolution=merge-duplicates") == true)
        let body = bodyObject(req)
        #expect(body["owner_id"] as? String == "owner-9")
        #expect(body["ingredient_key"] as? String == "unsalted butter")
        #expect(body["source"] as? String == "USDA_FDC")
        #expect(body["source_id"] as? String == "173430")
        #expect((body["custom_grams_per_unit"] as? [String: Any])?["cup"] as? Double == 227)
    }

    @Test func mappingDeleteFiltersByOwnerAndKey() async throws {
        let transport = NutritionMockTransport { _ in HTTPResponse(statusCode: 204) }
        try await client(transport, userId: "owner-9").deleteIngredientNutritionMapping(ingredientKey: "salt")
        let req = try #require(await transport.requests.first)
        #expect(req.method == "DELETE")
        let query = req.url.query ?? ""
        #expect(query.contains("owner_id=eq.owner-9"))
        #expect(query.contains("ingredient_key=eq.salt"))
    }

    @Test func resolveMappingDecodesOriginAndOverrides() async throws {
        let transport = NutritionMockTransport { _ in
            jsonResponse([[
                "source": "USDA_FDC", "source_id": "1", "origin": "platform",
                "custom_grams_per_unit": ["Cup": 120],
            ]])
        }
        let m = try #require(try await client(transport).resolveNutritionMapping(ingredientKey: "flour"))
        #expect(m.origin == .platform)
        #expect(m.customGramsPerUnit == ["cup": 120])
        let body = bodyObject(try #require(await transport.requests.first))
        #expect(body["p_ingredient_key"] as? String == "flour")
    }

    @Test func recipeLookupResolvesMappingsSearchesAndTotals() async throws {
        @Sendable func flourFact() -> [String: Any] { [
            "source": "USDA_FDC", "source_id": "flour-1", "description": "Wheat flour, white, all-purpose",
            "calories_kcal": 364, "protein_g": 10, "fat_g": 1, "carbs_g": 76, "fiber_g": 2.7, "sodium_mg": 2,
            "portions": [["unit": "cup", "grams": 125]],
        ] }
        let transport = NutritionMockTransport { req in
            let path = req.url.path
            let body = bodyObject(req)
            if path == "/rest/v1/rpc/resolve_nutrition_mapping" {
                if body["p_ingredient_key"] as? String == "all-purpose flour" {
                    return jsonResponse([["source": "USDA_FDC", "source_id": "flour-1", "origin": "user", "custom_grams_per_unit": [:]]])
                }
                return jsonResponse([Any]())
            }
            if path == "/rest/v1/nutrition_facts_cache" { return jsonResponse([flourFact()]) }
            if path == "/functions/v1/nutrition/search" { return jsonResponse(["hits": [butterHit()]]) }
            return jsonResponse([:], status: 404)
        }
        let flour = Ingredient.measured(name: "All-Purpose  Flour", quantity: .exact(amount: 2, unit: "cup"))
        let butter = Ingredient.measured(name: "butter", quantity: .exact(amount: 100, unit: "gram"))
        let saltAndPepper = Ingredient.measured(name: "salt and pepper", quantity: .exact(amount: 1, unit: "tsp"))
        let vague = Ingredient.vague(name: "parsley", description: "to garnish")

        let result = try await client(transport).lookupRecipeNutrition(ingredients: [flour, butter, saltAndPepper, vague])
        #expect(result.rows.count == 4)
        #expect(result.rows[0].origin == .user)
        #expect(result.rows[0].grams == 250) // cup portion
        #expect(result.rows[1].origin == .auto)
        #expect(result.rows[1].grams == 100)
        #expect(result.rows[2].isCompound)
        #expect(result.rows[2].fact == nil) // compounds never auto-match
        #expect(result.rows[3].isMeasured == false)
        #expect(result.needsReview)
        #expect(result.totals.matchedCount == 2)
        #expect(result.totals.totalCount == 3)
        #expect(abs(result.totals.caloriesKcal - (364 * 2.5 + 717)) < 0.001)

        // Compound + vague rows made no search request.
        let searches = await transport.requests.filter { $0.url.path == "/functions/v1/nutrition/search" }
        #expect(searches.count == 1)
    }

    @Test func mappedUSDAFoodCanBeReadFromMasterWhenCacheHasNoEnergy() async throws {
        let transport = NutritionMockTransport { req in
            switch req.url.path {
            case "/rest/v1/rpc/resolve_nutrition_mapping":
                return jsonResponse([[
                    "source": "USDA_FDC", "source_id": "173410", "origin": "user",
                    "custom_grams_per_unit": [" Cup ": 120, "tsp": "Infinity", "slice": -2, "tbsp": true],
                ]])
            case "/rest/v1/nutrition_facts_cache":
                return jsonResponse([["source": "USDA_FDC", "source_id": "173410", "calories_kcal": NSNull()]])
            case "/rest/v1/nutrition_foods_master":
                #expect(queryValue("source_id", in: req) == "eq.173410")
                return jsonResponse([butterHit()])
            default:
                Issue.record("Unexpected request: \(req.url)")
                return jsonResponse([:], status: 404)
            }
        }
        let row = try await client(transport).resolveIngredientNutrition(
            .measured(name: "butter", quantity: .exact(amount: 2, unit: "cup")), densityRules: []
        )
        #expect(row.origin == .user)
        #expect(row.mapping?.customGramsPerUnit == ["cup": 120])
        #expect(row.grams == 240)
    }

    @Test func fallbackToLexicalFoodSearchDoesNotApplyTheMissingMatchWeight() async throws {
        let transport = NutritionMockTransport { req in
            switch req.url.path {
            case "/rest/v1/rpc/resolve_nutrition_mapping":
                return jsonResponse([[
                    "source": "OPEN_FOOD_FACTS", "source_id": "missing", "origin": "user",
                    "custom_grams_per_unit": ["gram": 500],
                ]])
            case "/rest/v1/nutrition_facts_cache": return jsonResponse([])
            case "/functions/v1/nutrition/search": return jsonResponse([:], status: 503)
            case "/rest/v1/rpc/search_nutrition_foods":
                #expect(bodyObject(req)["p_query"] as? String == "butter")
                return jsonResponse([butterHit()])
            default: return jsonResponse([:], status: 404)
            }
        }
        let row = try await client(transport).resolveIngredientNutrition(
            .measured(name: "softened butter", quantity: .exact(amount: 10, unit: "gram")), densityRules: []
        )
        #expect(row.origin == .auto)
        #expect(row.grams == 10)
        #expect(row.mapping?.origin == .user)
    }

    @Test func nutritionGetAndDensityWireShape() async throws {
        let transport = NutritionMockTransport { req in
            if req.url.path == "/functions/v1/nutrition/get" {
                #expect(bodyObject(req)["source"] as? String == "USDA_FDC")
                #expect(bodyObject(req)["source_id"] as? String == "173410")
                return jsonResponse(["fact": butterHit()])
            }
            #expect(req.url.path == "/rest/v1/global_conversions")
            return jsonResponse([
                ["id": "valid", "from_unit": "ml", "to_unit": "grams", "factor": "0.92", "ingredient_name": "oil"],
                ["id": "bad", "from_unit": "ml", "to_unit": "gram", "factor": "Infinity"],
                ["id": "volume", "from_unit": "cup", "to_unit": "milliliter", "factor": 236.588],
            ])
        }
        let c = client(transport)
        #expect(try await c.nutritionGetFact(source: .usdaFdc, sourceId: "173410")?.sourceId == "173410")
        #expect(try await c.fetchGlobalGramDensityRules() == [DensityRule(fromUnit: "ml", factor: 0.92, ingredientName: "oil")])
        #expect(try await c.fetchGlobalConversionRules().map(\.id) == ["valid", "volume"])
    }

    @Test func rejectsNonfiniteNutritionAndUsesSpecificDensity() async throws {
        let fact = NutritionLookup.fact(from: [
            "source": "USDA_FDC", "source_id": "x", "calories_kcal": "NaN",
            "protein_g": true, "sodium_mg": "Infinity", "brand": NSNull(), "brand_owner": "Producer",
            "portions": [["unit": "cup", "grams": "Infinity"]],
        ])
        #expect(fact?.caloriesKcal == nil)
        #expect(fact?.proteinG == nil)
        #expect(fact?.sodiumMg == nil)
        #expect(fact?.portions.isEmpty == true)
        #expect(fact?.brand == "Producer")
        #expect(NutritionLookup.servingFactor(0) == nil)
        #expect(NutritionLookup.servingFactor(.infinity) == nil)
        #expect(NutritionLookup.servingFactor(.leastNonzeroMagnitude) == nil)
        #expect(NutritionLookup.servingFactor(2.5) == 0.4)
        let ingredient = Ingredient.measured(name: "olive oil", quantity: .exact(amount: 2, unit: "cup"))
        let rules = [
            DensityRule(fromUnit: "cup", factor: .infinity, ingredientName: "olive oil"),
            DensityRule(fromUnit: "cup", factor: 300, ingredientName: "oil"),
            DensityRule(fromUnit: "milliliter", factor: 0.92, ingredientName: "olive oil"),
            DensityRule(fromUnit: "cup", factor: 217, ingredientName: "olive oil"),
        ]
        #expect(NutritionLookup.grams(for: ingredient, fact: nil, mapping: nil, densityRules: rules)?.grams == 434)
        let badQuantity = Ingredient.measured(name: "oil", quantity: .fractional(whole: 0, numerator: 1, denominator: 0, unit: "cup"))
        #expect(NutritionLookup.grams(for: badQuantity, fact: fact, mapping: nil, densityRules: rules) == nil)

        let transport = NutritionMockTransport { _ in HTTPResponse(statusCode: 200) }
        await #expect(throws: SupabaseError.self) {
            try await client(transport).saveIngredientNutritionMapping(
                ingredientKey: "oil", source: .usdaFdc, sourceId: "x", customGramsPerUnit: ["cup": .infinity]
            )
        }
        #expect(await transport.requests.isEmpty)
    }

    @Test func cancellationStopsNutritionLookup() async throws {
        let c = client(DelayedNutritionTransport())
        let ing = Ingredient.measured(name: "oil", quantity: .exact(amount: 1, unit: "cup"))
        let task = Task { try await c.lookupRecipeNutrition(ingredients: [ing, ing]) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func gramDensityRulesKeepOnlyGramTargets() throws {
        let rules = [
            try ConversionRule(fromUnit: "cup", toUnit: "gram", factor: 120, ingredientName: "flour", priority: .house),
            try ConversionRule(fromUnit: "cup", toUnit: "milliliter", factor: 236, priority: .house),
        ]
        let density = NutritionLookup.gramDensityRules(rules)
        #expect(density == [DensityRule(fromUnit: "cup", factor: 120, ingredientName: "flour")])
        #expect(NutritionLookup.ingredientLookupKey("  Brown   Sugar ") == "brown sugar")
    }
}

@Suite("AI rewrite + remix jobs")
struct AIJobTests {
    @Test func rewriteStartSendsDefaultModelAndRequiredPromptWhenPrefsAreBlank() async throws {
        let transport = NutritionMockTransport { request in
            let prompt = bodyObject(request)["p_prompt"] as? String
            guard prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                return jsonResponse(["message": "Prompt is required"], status: 400)
            }
            return jsonResponse("job-123")
        }
        let id = try await client(transport).startRewrite(recipeId: "r1", prefs: AIJobPrefs())
        #expect(id == "job-123")
        let req = try #require(await transport.requests.first)
        #expect(req.url.path == "/rest/v1/rpc/rewrite_start")
        let body = bodyObject(req)
        #expect(body["p_recipe_id"] as? String == "r1")
        #expect(body["p_provider"] as? String == "gemini")
        #expect(body["p_model"] as? String == "gemini-2.5-flash")
        #expect((body["p_prompt"] as? String)?.contains("instructionId") == true)
        let c = client(transport)
        _ = try await c.startRewrite(recipeId: "r1", prefs: AIJobPrefs(prompt: "   "))
        _ = try await c.startRewrite(recipeId: "r1", prefs: AIJobPrefs(prompt: "Custom prompt"))
        let requests = await transport.requests
        #expect(bodyObject(requests[1])["p_prompt"] as? String == body["p_prompt"] as? String)
        #expect(bodyObject(requests[2])["p_prompt"] as? String == "Custom prompt")
    }

    @Test func remixStartSendsInstructionAndInputRecipeObject() async throws {
        let transport = NutritionMockTransport { _ in jsonResponse("job-9") }
        let recipe = Recipe(
            title: "Chili",
            servings: try Servings(amount: 4),
            ingredients: [
                .measured(name: "beef", quantity: .exact(amount: 1, unit: "pound"), preparation: "ground"),
                .vague(name: "salt", description: "to taste"),
            ],
            instructions: [Instruction(stepNumber: 1, text: "Brown the beef.")]
        )
        let prefs = AIJobPrefs(provider: .openAICompatible, model: "", prompt: "")
        _ = try await client(transport).startRemix(recipeId: recipe.id, instruction: "make it vegetarian", input: RemixInput(recipe: recipe), prefs: prefs)
        let body = bodyObject(try #require(await transport.requests.first))
        #expect(body["p_instruction"] as? String == "make it vegetarian")
        #expect(body["p_provider"] as? String == "openai-compatible")
        #expect(body["p_model"] as? String == "gpt-4o-mini")
        let input = try #require(body["p_input_recipe_json"] as? [String: Any])
        #expect(input["title"] as? String == "Chili")
        #expect(input["servings"] as? String == "4 servings")
        #expect(input["ingredients"] as? [String] == ["1 pound beef, ground", "salt (to taste)"])
        #expect(input["instructions"] as? [String] == ["Brown the beef."])
    }

    @Test func kickSurfacesWorkerNotConfigured() async throws {
        let transport = NutritionMockTransport { _ in
            jsonResponse(["message": "OCR_WORKER_NOT_CONFIGURED: set import_worker_config"], status: 400)
        }
        await #expect(throws: AIJobError.workerNotConfigured("OCR_WORKER_NOT_CONFIGURED: set import_worker_config")) {
            try await client(transport).kickAIJob(.remix, recipeId: "r1")
        }
    }

    @Test func pollingReturnsDoneRemixDraftAndPromotesIt() async throws {
        @Sendable func draft() -> [String: Any] { [
            "title": "Veggie Chili",
            "servings": ["amount": 4],
            "ingredients": [
                ["id": "i1", "type": "MEASURED", "name": "black beans", "quantity": ["type": "EXACT", "amount": 2, "unit": "cup"]],
                ["id": "i2", "type": "VAGUE", "name": "salt", "description": "to taste"],
            ],
            "instructions": [
                ["id": "s1", "stepNumber": 3, "text": "Simmer the beans.", "ingredientRefs": [["ingredientId": "i1"]]],
            ],
            "leftover": [],
        ] }
        let counter = Counter()
        let transport = NutritionMockTransport { req in
            #expect(req.url.path == "/rest/v1/remix_jobs")
            let n = counter.next()
            let status = n < 2 ? "CLAIMED" : "DONE"
            return jsonResponse([["id": "job-9", "status": status, "attempts": 1, "last_error": NSNull(), "result_json": n < 2 ? NSNull() as Any : draft() as Any]])
        }
        let snap = try await client(transport).waitForAIJob(.remix, jobId: "job-9", pollInterval: .milliseconds(5))
        #expect(snap.status == .done)
        let d = try #require(snap.remixDraft)
        #expect(d.title == "Veggie Chili")
        #expect(d.ingredients.count == 2)

        let recipe = d.toRecipe(parentRecipeId: "src", notes: "Remixed: make it vegetarian")
        #expect(recipe.parentRecipeId == "src")
        #expect(recipe.instructions.first?.stepNumber == 1)
        let ref = try #require(recipe.instructions.first?.ingredientRefs.first)
        #expect(ref.ingredientId == recipe.ingredients[0].id)
        #expect(recipe.ingredients[0].id != "i1")
    }

    @Test func rewriteResultAppliesSimplifiedStepsById() throws {
        let step1 = Instruction(id: "s1", stepNumber: 1, text: "Heat the pan and toast seeds for 2 minutes.")
        let step2 = Instruction(id: "s2", stepNumber: 2, text: "Serve.")
        let recipe = Recipe(title: "Seeds", instructions: [step1, step2])
        let payload: [String: Any] = ["rewritten": [
            ["instructionId": "s1", "simplifiedSteps": [["text": "Heat the pan"], ["text": "Toast seeds", "durationSec": 120]]],
            ["instructionId": "missing", "simplifiedSteps": [["text": "x"]]],
        ]]
        let snap = AIJobSnapshot(
            id: "j", status: .done, lastError: nil, attempts: 1,
            resultJSON: try JSONSerialization.data(withJSONObject: payload)
        )
        let applied = RewriteResult.apply(snap.rewrittenSteps, to: recipe)
        #expect(applied.instructions[0].simplifiedSteps?.map(\.durationSec) == [nil, 120])
        #expect(applied.instructions[1].simplifiedSteps == nil)
        #expect(applied.id == recipe.id)
    }

    @Test func malformedRewriteFieldsDoNotDiscardValidSteps() throws {
        let data = Data("""
        {"rewritten":[
          null,
          {"instructionId":"a","simplifiedSteps":[
            {"text":"Stir","durationSec":"garbage","temperature":{"value":200,"unit":"invalid"}},
            {"text":12},
            {"text":"Bake","durationSec":90,"temperature":{"value":200,"unit":"CELSIUS"}}
          ]},
          {"instructionId":"b","simplifiedSteps":[{"text":"Plate","notes":"Serve warm"}]}
        ]}
        """.utf8)
        let steps = RewriteResult.simplifiedSteps(from: data)
        #expect(steps["a"] == [
            SimplifiedStep(text: "Stir"),
            SimplifiedStep(text: "Bake", durationSec: 90, temperature: Temperature(value: 200, unit: .celsius)),
        ])
        #expect(steps["b"] == [SimplifiedStep(text: "Plate", notes: "Serve warm")])
    }

    @Test func pollingTimesOutEvenWhileARequestIsInFlightAndPropagatesCancellation() async throws {
        let c = client(DelayedNutritionTransport())
        await #expect(throws: AIJobError.timedOut) {
            try await c.waitForAIJob(.rewrite, jobId: "r", timeout: .milliseconds(25))
        }
        let task = Task { try await c.waitForAIJob(.remix, jobId: "r") }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func missingJobFailsAndMalformedNumericFieldsCannotTrap() async throws {
        let missing = client(NutritionMockTransport { _ in jsonResponse([]) })
        await #expect(throws: AIJobError.failed("This AI job is no longer available.")) {
            try await missing.waitForAIJob(.rewrite, jobId: "r")
        }
        let c = client(NutritionMockTransport { _ in
            jsonResponse([["id": "r", "status": "DONE", "attempts": "1e100", "result_json": 4]])
        })
        let snapshot = try await c.fetchAIJob(.remix, jobId: "r")
        #expect(snapshot?.attempts == 0)
        #expect(snapshot?.remixDraft == nil)
        #expect(RemixDraft.decode(Data(#"{"title":"Remix","ingredients":"invalid","instructions":[]}"#.utf8)) == nil)
        #expect(RemixDraft.decode(Data(#"{"title":"Remix","ingredients":[],"instructions":[]}"#.utf8))?.title == "Remix")
    }

    @Test func cancelledJobIsDistinguishedFromFailure() {
        let snap = AIJobSnapshot(id: "j", status: .failed, lastError: "CANCELLED", attempts: 0, resultJSON: nil)
        #expect(snap.wasCancelled)
        #expect(snap.remixDraft == nil)
    }
}

/// Thread-safe call counter for the polling test.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let v = value
        value += 1
        return v
    }
}

@Suite("Storage, extras and share links")
struct StorageAndShareTests {
    @Test func coverUploadIsContentAddressedAndKeepsEarlierObjects() async throws {
        let transport = NutritionMockTransport { _ in HTTPResponse(statusCode: 200) }
        let data = Data("jpeg-bytes".utf8)
        let path = try await client(transport, userId: "u1").uploadRecipeCover(
            recipeId: "rec", imageData: data, thumbnailData: Data("thumb".utf8), previousPath: "u1/recipes/rec-old.jpg"
        )
        #expect(path.hasPrefix("u1/recipes/rec-"))
        #expect(path.hasSuffix(".jpg"))
        #expect(path == SupabaseClient.coverObjectKey(prefix: "u1/recipes", id: "rec", bytes: data, ext: "jpg"))
        let reqs = await transport.requests
        #expect(reqs.count == 2)
        #expect(reqs[0].url.path == "/storage/v1/object/covers/\(path)")
        #expect(reqs[0].headers["cache-control"] == "max-age=31536000, immutable")
        #expect(reqs[1].method == "POST")
        #expect(reqs[1].url.path == "/storage/v1/object/covers/\(path).thumb.jpg")
    }

    @Test func cookingPhotoPathIsOwnerEventScoped() async throws {
        let transport = NutritionMockTransport { _ in HTTPResponse(statusCode: 200) }
        let path = try await client(transport, userId: "u1").uploadCookingPhoto(eventId: "ev", jpegData: Data([1, 2]))
        #expect(path.hasPrefix("u1/ev/"))
        let req = try #require(await transport.requests.first)
        #expect(req.url.path.hasPrefix("/storage/v1/object/cooking-photos/u1/ev/"))
    }

    @Test func shoppingListItemsRoundTrip() async throws {
        let transport = NutritionMockTransport { req in
            if req.method == "GET" {
                return jsonResponse([["id": "x", "name": "Paper towels", "quantity_text": NSNull(), "checked": true]])
            }
            return jsonResponse([["id": "y", "name": "Milk", "quantity_text": "1 gal", "checked": false]], status: 201)
        }
        let c = client(transport, userId: "u1")
        let items = try await c.listShoppingListItems()
        #expect(items == [ShoppingListExtraItem(id: "x", name: "Paper towels", checked: true)])
        let added = try await c.addShoppingListItem(name: "Milk", quantityText: "1 gal")
        #expect(added?.quantityText == "1 gal")
        let insert = await transport.requests[1]
        #expect(bodyObject(insert)["owner_id"] as? String == "u1")
    }

    @Test func shoppingReadsAllPagesAndOfflineMutationsAreOwnerScopedAndIdempotent() async throws {
        let transport = NutritionMockTransport { req in
            switch req.method {
            case "GET":
                #expect(queryValue("owner_id", in: req) == "eq.u1")
                #expect(queryValue("order", in: req) == "id.asc")
                if let cursor = queryValue("id", in: req) {
                    #expect(cursor == "gt.0499")
                    return jsonResponse([["id": "0500", "name": "Last"]])
                }
                let rows = (0..<500).map { ["id": String(format: "%04d", $0), "name": "Item"] }
                return jsonResponse(rows)
            case "POST":
                #expect(req.headers["Prefer"] == "resolution=ignore-duplicates,return=minimal")
                #expect(queryValue("on_conflict", in: req) == "id")
                let row = bodyObject(req)
                #expect(row["id"] as? String == "same-id")
                #expect(row["owner_id"] as? String == "u1")
                #expect(row["checked"] as? Bool == false)
                #expect(row["note"] as? String == "organic")
            case "PATCH", "DELETE":
                #expect(queryValue("owner_id", in: req) == "eq.u1")
                #expect(queryValue("id", in: req) == "eq.same-id")
                if req.method == "PATCH" { #expect(bodyObject(req)["checked"] as? Bool == true) }
            default:
                Issue.record("Unexpected shopping request: \(req.method)")
            }
            return HTTPResponse(statusCode: 204)
        }
        let c = client(transport, userId: "u1")
        #expect(try await c.listShoppingListItems(ownerId: "u1").count == 501)
        let item = ShoppingListExtraItem(id: "same-id", name: "Apples", note: "organic")
        try await c.insertShoppingListItemIfMissing(item, ownerId: "u1")
        try await c.insertShoppingListItemIfMissing(item, ownerId: "u1")
        try await c.setShoppingListItemChecked(id: item.id, checked: true, ownerId: "u1")
        try await c.deleteShoppingListItem(id: item.id, ownerId: "u1")
        await #expect(throws: SupabaseError.self) {
            try await c.insertShoppingListItemIfMissing(item, ownerId: "other")
        }
        await #expect(throws: SupabaseError.self) {
            try await c.listShoppingListItems(ownerId: "other")
        }
        #expect(await transport.requests.count == 6)
    }

    @Test func shoppingRejectsAnInFlightResponseAfterSignOut() async {
        let reader = SigningOutShoppingTransport()
        let readClient = client(reader)
        await reader.signOutDuringNextRequest(readClient)
        await #expect(throws: SupabaseError.self) {
            try await readClient.listShoppingListItems(ownerId: "user-1")
        }

        let writer = SigningOutShoppingTransport()
        let writeClient = client(writer)
        await writer.signOutDuringNextRequest(writeClient)
        await #expect(throws: SupabaseError.self) {
            try await writeClient.setShoppingListItemChecked(id: "item", checked: true, ownerId: "user-1")
        }
    }

    @Test func cookingPhotoSigningAndCleanupUseStorageContract() async throws {
        let transport = NutritionMockTransport { req in
            if req.method == "POST" {
                #expect(req.url.path == "/storage/v1/object/sign/cooking-photos/u1/ev/p.jpg")
                #expect(bodyObject(req)["expiresIn"] as? Int == 3600)
                return jsonResponse(["signedURL": "/object/sign/cooking-photos/u1/ev/p.jpg?token=signed"])
            }
            #expect(req.method == "DELETE")
            #expect(req.url.path == "/storage/v1/object/cooking-photos")
            #expect(bodyObject(req)["prefixes"] as? [String] == ["u1/ev/p.jpg"])
            return HTTPResponse(statusCode: 200)
        }
        let c = client(transport, userId: "u1")
        let url = try await c.cookingPhotoURL(path: "u1/ev/p.jpg")
        #expect(url.absoluteString == "https://example.supabase.co/storage/v1/object/sign/cooking-photos/u1/ev/p.jpg?token=signed")
        try await c.deleteCookingPhotos(paths: ["u1/ev/p.jpg", "u2/ev/p.jpg"], ownerId: "u1")
        await #expect(throws: SupabaseError.self) {
            try await c.deleteCookingPhotos(paths: ["u2/ev/p.jpg"], ownerId: "u2")
        }
        #expect(await transport.requests.count == 2)
    }

    @Test func shareLinksUseCanonicalOrigin() {
        #expect(RecipeShareLinks.bareRecipeURL(recipeId: "abc").absoluteString == "https://cookyourbooks.app/r/abc")
        #expect(RecipeShareLinks.recipeURL(collectionId: "c", recipeId: "r").absoluteString == "https://cookyourbooks.app/collections/c/recipes/r")
    }
}

@Suite("Cook Mode duration parsing")
struct DurationParserTests {
    private func seconds(_ text: String) -> [Int] {
        CookingDurationParser.parse(text).map(\.seconds)
    }

    @Test func simpleUnits() {
        #expect(seconds("Simmer for 15 minutes, stirring.") == [900])
        #expect(seconds("Rest 45 seconds") == [45])
        #expect(seconds("Bake 2 hours") == [7200])
        #expect(seconds("Cook 5 mins") == [300])
        #expect(seconds("Microwave 90s") == [90])
    }

    @Test func compoundDurationsMerge() {
        #expect(seconds("Roast for 1 hr 30 min until golden") == [5400])
        #expect(seconds("Braise 1 hour and 15 minutes") == [4500])
        #expect(seconds("Proof 1h30m") == [5400])
    }

    @Test func fractionsWordsAndRanges() {
        #expect(seconds("Chill for half an hour") == [1800])
        #expect(seconds("Bake 1½ hours") == [5400])
        #expect(seconds("Bake 1 1/2 hours") == [5400])
        #expect(seconds("Let it sit an hour") == [3600])
        #expect(seconds("Boil two minutes") == [120])
        let range = CookingDurationParser.parse("Bake at 350°F for 25-30 minutes")
        #expect(range.map(\.seconds) == [1500])
        #expect(range.first?.maxSeconds == 1800)
        #expect(range.first?.label == "25-30 minutes")
    }

    @Test func multipleAndNonDurations() {
        #expect(seconds("Sear 2 minutes, then flip and cook 3 minutes more") == [120, 180])
        #expect(seconds("Preheat oven to 350°F. Use a 9 inch pan.") == [])
        #expect(seconds("Add 2 m of twine") == [])
        #expect(seconds("Season as needed") == [])
    }

    @Test func stepDurationsPreferSimplifiedStepsAndDedupe() {
        let step = Instruction(
            stepNumber: 1,
            text: "Toast the seeds for 2 minutes, then simmer 10 minutes.",
            simplifiedSteps: [SimplifiedStep(text: "Toast the seeds", durationSec: 120)]
        )
        let ds = CookingDurationParser.durations(for: step)
        #expect(ds.map(\.seconds) == [120, 600])
        #expect(ds.first?.label == "2 min")
    }

    @Test func untrustedDurationsCannotOverflowOrStartUnexpectedTimers() {
        #expect(seconds("Wait 99999999999999999999999 hours") == [])
        #expect(seconds("Wait -3 minutes") == [])
        #expect(seconds("Wait 1/0 minutes") == [])
        let range = CookingDurationParser.parse("Rest 5–9999999999999999999999 seconds")
        #expect(range.first?.seconds == 5)
        #expect(range.first?.maxSeconds == nil)
        let step = Instruction(
            stepNumber: 1, text: "Wait 5 minutes",
            simplifiedSteps: [SimplifiedStep(text: "Rest", durationSec: .max)]
        )
        #expect(CookingDurationParser.durations(for: step).map(\.seconds) == [300])
    }

    @Test func clockFormatting() {
        #expect(CookingDurationParser.formatClock(65) == "01:05")
        #expect(CookingDurationParser.formatClock(3725) == "1:02:05")
        #expect(CookingDurationParser.formatClock(5400, style: .words) == "1 hr 30 min")
    }
}
