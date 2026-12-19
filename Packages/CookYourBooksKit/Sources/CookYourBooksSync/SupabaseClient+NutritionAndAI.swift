import CookYourBooksDomain
import Foundation
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

// Wire-compatible Swift ports of the web client's recipe-adjacent online APIs:
//
// - Nutrition  — `apps/web/src/nutrition/api.ts` + `useRecipeNutrition.ts`
//   (`nutrition` Edge Function `/search` + `/get`, `resolve_nutrition_mapping`,
//   `search_nutrition_foods`, `ingredient_nutrition_mappings` upsert/delete).
// - AI jobs    — `apps/web/src/import/api.ts` rewrite/remix section + the
//   `useRewriteJob` / `useRemixJob` hooks (`rewrite_start` / `remix_start` RPCs,
//   `*_kick`, `*_cancel`, and the `rewrite_jobs` / `remix_jobs` rows).
// - Storage    — `recipe/coverApi.ts` (`covers` bucket) and `cooking/photos.tsx`
//   (`cooking-photos` bucket).
// - Extras     — `pages/PantrySection.tsx` (`shopping_list_items`).
// - Share URLs — `share/shareUrl.ts`.
//
// Plus `CookingDurationParser`, the pure "15 minutes" → 900s detector behind
// Cook Mode's timer chips (kept here so it's unit-tested on Linux CI).

// MARK: - Loose JSON helpers

enum LooseJSON {
    static func object(_ data: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    /// PostgREST renders `numeric` as a JSON number, but be tolerant of strings.
    static func double(_ any: Any?) -> Double? {
        let value: Double?
        switch any {
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): value = n.doubleValue
        case let s as String: value = Double(s)
        default: value = nil
        }
        return value.flatMap { $0.isFinite ? $0 : nil }
    }

    static func string(_ any: Any?) -> String? {
        switch any {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    static func encode(_ obj: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }
}

// MARK: - Nutrition models

/// Where an ingredient's nutrition match came from.
public enum NutritionMatchOrigin: String, Sendable, Hashable {
    /// The user's own `ingredient_nutrition_mappings` row.
    case user
    /// The platform-default mapping (owner_id NULL).
    case platform
    /// Provisional top search hit — the user hasn't confirmed it.
    case auto
    /// Nothing matched (or the ingredient isn't measured).
    case none
}

/// `resolve_nutrition_mapping` result row.
public struct ResolvedNutritionMapping: Sendable, Hashable {
    public let source: NutritionSource
    public let sourceId: String
    public let customGramsPerUnit: [String: Double]
    public let origin: NutritionMatchOrigin

    public init(source: NutritionSource, sourceId: String, customGramsPerUnit: [String: Double] = [:], origin: NutritionMatchOrigin) {
        self.source = source
        self.sourceId = sourceId
        self.customGramsPerUnit = customGramsPerUnit
        self.origin = origin
    }
}

/// One ingredient's resolved nutrition (mirrors `IngredientNutritionRow` on the web).
public struct IngredientNutritionRow: Sendable, Hashable, Identifiable {
    public var id: String { ingredientId }
    public let ingredientId: String
    public let ingredientName: String
    /// `ingredient_nutrition_mappings.ingredient_key` for this ingredient.
    public let lookupKey: String
    public let isMeasured: Bool
    public let grams: Double?
    public let approximate: Bool
    public let fact: NutritionFact?
    public let origin: NutritionMatchOrigin
    /// "salt and pepper" names two foods: auto-match declines on purpose.
    public let isCompound: Bool
    public let mapping: ResolvedNutritionMapping?

    public init(
        ingredientId: String,
        ingredientName: String,
        lookupKey: String,
        isMeasured: Bool,
        grams: Double?,
        approximate: Bool,
        fact: NutritionFact?,
        origin: NutritionMatchOrigin,
        isCompound: Bool = false,
        mapping: ResolvedNutritionMapping? = nil
    ) {
        self.ingredientId = ingredientId
        self.ingredientName = ingredientName
        self.lookupKey = lookupKey
        self.isMeasured = isMeasured
        self.grams = grams
        self.approximate = approximate
        self.fact = fact
        self.origin = origin
        self.isCompound = isCompound
        self.mapping = mapping
    }

    /// Counted in the totals: has both a food and a gram weight.
    public var isCounted: Bool { fact != nil && grams != nil }
}

public struct RecipeNutritionResult: Sendable, Hashable {
    public let rows: [IngredientNutritionRow]
    public let totals: NutrientTotals
    /// Some rows are provisional auto-matches the user may want to review.
    public let needsReview: Bool
    /// Per-ingredient lookup failures (network etc.) — non-fatal, like the web's console.warn.
    public let errors: [String]

    public init(rows: [IngredientNutritionRow], needsReview: Bool, errors: [String] = []) {
        self.rows = rows
        self.totals = NutritionLookup.totals(for: rows)
        self.needsReview = needsReview
        self.errors = errors
    }

    public func replacing(_ row: IngredientNutritionRow) -> RecipeNutritionResult {
        let next = rows.map { $0.ingredientId == row.ingredientId ? row : $0 }
        return RecipeNutritionResult(rows: next, needsReview: next.contains { $0.origin == .auto }, errors: errors)
    }
}

/// Pure helpers shared by the resolver and the UI.
public enum NutritionLookup {
    /// `ingredientLookupKey` in `packages/domain/src/services/nutritionMath.ts`.
    public static func ingredientLookupKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// `source|source_id` — the stable identity the signal tables store.
    public static func factKey(_ fact: NutritionFact) -> String {
        "\(fact.source.rawValue)|\(fact.sourceId)"
    }

    /// Only rules that convert straight to grams are usable (`conversions.ts`).
    public static func gramDensityRules(_ rules: [ConversionRule]) -> [DensityRule] {
        rules.compactMap { r in
            let to = r.toUnit.lowercased()
            guard to == "gram" || to == "g" || to == "grams" else { return nil }
            return DensityRule(fromUnit: r.fromUnit, factor: r.factor, ingredientName: r.ingredientName)
        }
    }

    /// Pre-narrow density rules to those sharing a token with the ingredient
    /// (generic rules always pass) — same filter as `useRecipeNutrition`.
    public static func relevantRules(_ rules: [DensityRule], ingredientName: String) -> [DensityRule] {
        let tokens = Set(NutritionMath.tokenizeIngredient(ingredientName))
        return rules.filter { r in
            guard let name = r.ingredientName, !name.isEmpty else { return true }
            return NutritionMath.tokenizeIngredient(name).contains { tokens.contains($0) }
        }
    }

    /// Grams for a measured ingredient given its matched food + mapping override.
    public static func grams(
        for ingredient: Ingredient,
        fact: NutritionFact?,
        mapping: ResolvedNutritionMapping?,
        densityRules: [DensityRule]
    ) -> GramsConversionResult? {
        guard ingredient.isMeasured, let qty = ingredient.quantity else { return nil }
        let amount: Double
        if case .range(let min, let max, _) = qty {
            amount = min / 2 + max / 2
        } else {
            amount = qty.numericValue
        }
        guard amount.isFinite, amount >= 0 else { return nil }
        let rules = relevantRules(densityRules, ingredientName: ingredient.name)
            .filter { $0.factor.isFinite && $0.factor > 0 }
            .sorted { ($0.ingredientName?.count ?? 0) > ($1.ingredientName?.count ?? 0) }
        let ctx = NutritionConversionContext(
            densityRules: rules,
            portions: fact?.portions.filter { $0.grams.isFinite && $0.grams > 0 } ?? [],
            overrideGramsPerUnit: mapping?.customGramsPerUnit.filter { $0.value.isFinite && $0.value > 0 } ?? [:]
        )
        let conversion = NutritionMath.quantityToGrams(
            amount: amount,
            unit: qty.unit,
            ingredientName: ingredient.name,
            context: ctx
        )
        return conversion.flatMap { $0.grams.isFinite ? $0 : nil }
    }

    public static func servingFactor(_ servings: Double?) -> Double? {
        guard let servings, servings.isFinite, servings > 0 else { return nil }
        let factor = 1 / servings
        return factor.isFinite ? factor : nil
    }

    public static func totals(for rows: [IngredientNutritionRow]) -> NutrientTotals {
        let items: [(grams: Double, approximate: Bool, fact: NutritionFact?)] = rows.compactMap { r in
            guard let g = r.grams, g.isFinite, g >= 0, r.fact?.caloriesKcal?.isFinite == true else { return nil }
            return (g, r.approximate, r.fact)
        }
        return NutritionMath.totalNutrition(
            ingredients: items,
            totalIngredientCount: rows.filter(\.isMeasured).count
        )
    }

    // MARK: Wire decoding

    /// Decodes a snake_case `NutritionFact` row (`nutrition_facts_cache`,
    /// `nutrition_foods_master`, or an Edge Function hit).
    public static func fact(from dict: [String: Any]) -> NutritionFact? {
        guard let rawSource = LooseJSON.string(dict["source"]),
              let source = NutritionSource(rawValue: rawSource),
              let sourceId = LooseJSON.string(dict["source_id"])
        else { return nil }
        var portions: [NutritionPortion] = []
        if let arr = dict["portions"] as? [[String: Any]] {
            for p in arr {
                guard let unit = LooseJSON.string(p["unit"]), let grams = LooseJSON.double(p["grams"]), grams > 0 else {
                    continue
                }
                portions.append(NutritionPortion(unit: unit, grams: grams))
            }
        }
        return NutritionFact(
            source: source,
            sourceId: sourceId,
            description: LooseJSON.string(dict["description"]) ?? "",
            brand: LooseJSON.string(dict["brand"] ?? dict["brand_owner"]).flatMap { $0.isEmpty ? nil : $0 }
                ?? LooseJSON.string(dict["brand_owner"]),
            caloriesKcal: LooseJSON.double(dict["calories_kcal"]),
            proteinG: LooseJSON.double(dict["protein_g"]),
            fatG: LooseJSON.double(dict["fat_g"]),
            saturatedFatG: LooseJSON.double(dict["saturated_fat_g"]),
            carbsG: LooseJSON.double(dict["carbs_g"]),
            sugarG: LooseJSON.double(dict["sugar_g"]),
            fiberG: LooseJSON.double(dict["fiber_g"]),
            sodiumMg: LooseJSON.double(dict["sodium_mg"]),
            portions: portions
        )
    }

    public static func facts(fromArray any: Any?) -> [NutritionFact] {
        guard let arr = any as? [[String: Any]] else { return [] }
        return arr.compactMap(fact(from:))
    }
}

// MARK: - Nutrition API

extension SupabaseClient {
    /// `config` is an immutable `Sendable` constant, but cross-module reads of an
    /// actor's `let` still need `await`; this lets `@MainActor` views build cover
    /// URLs synchronously.
    public nonisolated var connectionConfig: SupabaseConfig { config }

    /// The signed-in user's id, or `unauthenticated`.
    func requireUserId() throws -> String {
        guard let session, !session.userId.isEmpty, !session.accessToken.isEmpty else {
            throw SupabaseError.unauthenticated
        }
        return session.userId
    }

    /// `POST /functions/v1/nutrition/search` — USDA master (generic-only unless
    /// `includeBranded`) → semantic → Open Food Facts. The function caches hits.
    public func nutritionSearch(query: String, limit: Int = 10, includeBranded: Bool = false) async throws -> [NutritionFact] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let body = try LooseJSON.encode(["q": q, "limit": limit, "include_branded": includeBranded] as [String: Any])
        let data = try await invokeFunction("nutrition/search", jsonBody: body)
        let obj = LooseJSON.object(data) as? [String: Any]
        return NutritionLookup.facts(fromArray: obj?["hits"])
    }

    /// `POST /functions/v1/nutrition/get` — one cached fact by identity.
    public func nutritionGetFact(source: NutritionSource, sourceId: String) async throws -> NutritionFact? {
        let body = try LooseJSON.encode(["source": source.rawValue, "source_id": sourceId])
        let data = try await invokeFunction("nutrition/get", jsonBody: body)
        guard let obj = LooseJSON.object(data) as? [String: Any], let fact = obj["fact"] as? [String: Any] else {
            return nil
        }
        return NutritionLookup.fact(from: fact)
    }

    /// The cache holds Edge Function hits. Direct USDA searches can return
    /// foods that only exist in the master table.
    public func readCachedNutritionFact(source: NutritionSource, sourceId: String) async throws -> NutritionFact? {
        let filters = [
            URLQueryItem(name: "source", value: "eq.\(source.rawValue)"),
            URLQueryItem(name: "source_id", value: "eq.\(sourceId)"),
            URLQueryItem(name: "limit", value: "1"),
        ]
        let data = try await restSelect(table: "nutrition_facts_cache", queryItems: filters)
        let cached = NutritionLookup.facts(fromArray: LooseJSON.object(data)).first
        if cached?.caloriesKcal != nil || source != .usdaFdc { return cached }
        let master = try await restSelect(table: "nutrition_foods_master", queryItems: filters)
        return NutritionLookup.facts(fromArray: LooseJSON.object(master)).first ?? cached
    }

    /// `search_nutrition_foods(p_query, p_limit, p_generic_only)` — direct lexical
    /// search over the USDA master table (OR retrieval, head-noun ranked).
    public func searchNutritionFoods(query: String, limit: Int = 10, genericOnly: Bool = true) async throws -> [NutritionFact] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let body = try LooseJSON.encode(["p_query": q, "p_limit": limit, "p_generic_only": genericOnly] as [String: Any])
        let data = try await rpc("search_nutrition_foods", jsonBody: body)
        return NutritionLookup.facts(fromArray: LooseJSON.object(data))
    }

    /// `resolve_nutrition_mapping(p_ingredient_key)` — user row first, then platform default.
    public func resolveNutritionMapping(ingredientKey: String) async throws -> ResolvedNutritionMapping? {
        let body = try LooseJSON.encode(["p_ingredient_key": ingredientKey])
        let data = try await rpc("resolve_nutrition_mapping", jsonBody: body)
        let any = LooseJSON.object(data)
        let row: [String: Any]? = (any as? [[String: Any]])?.first ?? (any as? [String: Any])
        guard let row,
              let rawSource = LooseJSON.string(row["source"]),
              let source = NutritionSource(rawValue: rawSource),
              let sourceId = LooseJSON.string(row["source_id"])
        else { return nil }
        var custom: [String: Double] = [:]
        if let dict = row["custom_grams_per_unit"] as? [String: Any] {
            for (k, v) in dict {
                if let d = LooseJSON.double(v), d > 0 {
                    custom[k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = d
                }
            }
        }
        let origin: NutritionMatchOrigin = LooseJSON.string(row["origin"]) == "platform" ? .platform : .user
        return ResolvedNutritionMapping(source: source, sourceId: sourceId, customGramsPerUnit: custom, origin: origin)
    }

    /// Upsert the caller's mapping on `(owner_id, ingredient_key)`.
    public func saveIngredientNutritionMapping(
        ingredientKey: String,
        source: NutritionSource,
        sourceId: String,
        customGramsPerUnit: [String: Double] = [:]
    ) async throws {
        let ownerId = try requireUserId()
        guard customGramsPerUnit.values.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw SupabaseError.invalidResponse("Grams per unit must be a positive, finite number.")
        }
        let row: [String: Any] = [
            "owner_id": ownerId,
            "ingredient_key": ingredientKey,
            "source": source.rawValue,
            "source_id": sourceId,
            "custom_grams_per_unit": customGramsPerUnit,
        ]
        try await restUpsert(
            table: "ingredient_nutrition_mappings",
            jsonBody: LooseJSON.encode(row),
            onConflict: "owner_id,ingredient_key"
        )
    }

    /// Drop the caller's mapping; resolution falls back to platform default / auto-search.
    public func deleteIngredientNutritionMapping(ingredientKey: String) async throws {
        let ownerId = try requireUserId()
        try await restDelete(table: "ingredient_nutrition_mappings", filterQuery: [
            URLQueryItem(name: "owner_id", value: "eq.\(ownerId)"),
            URLQueryItem(name: "ingredient_key", value: "eq.\(ingredientKey)"),
        ])
    }

    public func fetchGlobalConversionRules() async throws -> [ConversionRule] {
        let data = try await restSelect(table: "global_conversions", queryItems: [
            URLQueryItem(name: "select", value: "id,from_unit,to_unit,factor,ingredient_name"),
        ])
        guard let rows = LooseJSON.object(data) as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let from = LooseJSON.string(row["from_unit"]),
                  let to = LooseJSON.string(row["to_unit"]),
                  let factor = LooseJSON.double(row["factor"]) else { return nil }
            let name = LooseJSON.string(row["ingredient_name"])
            return try? ConversionRule(
                id: LooseJSON.string(row["id"]) ?? "\(from)|\(to)|\(name ?? "")",
                fromUnit: from, toUnit: to, factor: factor, ingredientName: name, priority: .global
            )
        }
    }

    /// Platform `global_conversions` rows that convert to grams (densities).
    public func fetchGlobalGramDensityRules() async throws -> [DensityRule] {
        NutritionLookup.gramDensityRules(try await fetchGlobalConversionRules())
    }

    /// Resolve one ingredient exactly like `useRecipeNutrition`: persisted mapping →
    /// cached fact (dropping calorie-less rows) → auto search (skipped for compounds).
    public func resolveIngredientNutrition(_ ing: Ingredient, densityRules: [DensityRule]) async throws -> IngredientNutritionRow {
        let key = NutritionLookup.ingredientLookupKey(ing.name)
        let compound = IngredientTermExtractor.extract(ing.name).compound
        guard ing.isMeasured else {
            return IngredientNutritionRow(
                ingredientId: ing.id, ingredientName: ing.name, lookupKey: key, isMeasured: false,
                grams: nil, approximate: false, fact: nil, origin: .none, isCompound: compound
            )
        }
        let mapping = try await resolveNutritionMapping(ingredientKey: key)
        var fact: NutritionFact?
        var origin: NutritionMatchOrigin = .none
        if let mapping {
            fact = try await readCachedNutritionFact(source: mapping.source, sourceId: mapping.sourceId)
            if fact?.caloriesKcal == nil { fact = nil } else { origin = mapping.origin }
        }
        if fact == nil, !compound {
            let hits = try await searchUsableNutritionFacts(query: ing.name, limit: 5)
            if let top = hits.first {
                fact = top
                origin = .auto
            }
        }
        let usableMapping = origin == .user || origin == .platform ? mapping : nil
        let conv = NutritionLookup.grams(for: ing, fact: fact, mapping: usableMapping, densityRules: densityRules)
        return IngredientNutritionRow(
            ingredientId: ing.id,
            ingredientName: ing.name,
            lookupKey: key,
            isMeasured: true,
            grams: conv?.grams,
            approximate: conv?.approximate ?? false,
            fact: fact,
            origin: origin,
            isCompound: compound,
            mapping: mapping
        )
    }

    /// Prefer the Edge Function's ranked and cached results. The lexical RPC
    /// can still resolve USDA foods when the Edge Function is unavailable.
    public func searchUsableNutritionFacts(query: String, limit: Int, includeBranded: Bool = false) async throws -> [NutritionFact] {
        let hits: [NutritionFact]
        do {
            hits = try await nutritionSearch(query: query, limit: limit, includeBranded: includeBranded)
        } catch SupabaseError.unauthenticated {
            throw SupabaseError.unauthenticated
        } catch {
            try Task.checkCancellation()
            let terms = IngredientTermExtractor.extract(query).normalized
            return try await searchNutritionFoods(
                query: terms.isEmpty ? query : terms, limit: limit, genericOnly: !includeBranded
            ).filter { $0.caloriesKcal != nil }
        }
        var seen: Set<String> = []
        return hits.filter { $0.caloriesKcal != nil && seen.insert(NutritionLookup.factKey($0)).inserted }
    }

    /// Resolve every ingredient of a recipe and compute the totals. Per-row
    /// failures are collected (not thrown); auth failures are thrown.
    public func lookupRecipeNutrition(ingredients: [Ingredient], densityRules: [DensityRule] = []) async throws -> RecipeNutritionResult {
        _ = try requireUserId()
        var rows: [IngredientNutritionRow] = []
        var errors: [String] = []
        for ing in ingredients {
            try Task.checkCancellation()
            do {
                rows.append(try await resolveIngredientNutrition(ing, densityRules: densityRules))
            } catch SupabaseError.unauthenticated {
                throw SupabaseError.unauthenticated
            } catch {
                try Task.checkCancellation()
                errors.append("\(ing.name): \(error.localizedDescription)")
                rows.append(IngredientNutritionRow(
                    ingredientId: ing.id,
                    ingredientName: ing.name,
                    lookupKey: NutritionLookup.ingredientLookupKey(ing.name),
                    isMeasured: ing.isMeasured,
                    grams: nil,
                    approximate: false,
                    fact: nil,
                    origin: .none,
                    isCompound: IngredientTermExtractor.extract(ing.name).compound
                ))
            }
        }
        try Task.checkCancellation()
        return RecipeNutritionResult(rows: rows, needsReview: rows.contains { $0.origin == .auto }, errors: errors)
    }
}

// MARK: - AI rewrite / remix jobs

public enum AIJobKind: String, Sendable, Hashable {
    case rewrite
    case remix

    public var table: String { "\(rawValue)_jobs" }
    public var prefsTable: String { "user_\(rawValue)_prefs" }
}

public enum AIJobStatus: String, Sendable, Hashable, Codable {
    case pending = "PENDING"
    case claimed = "CLAIMED"
    case done = "DONE"
    case failed = "FAILED"

    public var isTerminal: Bool { self == .done || self == .failed }
}

public enum AIProvider: String, Sendable, Hashable, CaseIterable {
    case gemini
    case openAICompatible = "openai-compatible"

    /// `DEFAULT_REWRITE_MODEL_BY_PROVIDER` / `DEFAULT_REMIX_MODEL_BY_PROVIDER`.
    public var defaultModel: String {
        switch self {
        case .gemini: "gemini-2.5-flash"
        case .openAICompatible: "gpt-4o-mini"
        }
    }
}

/// `user_rewrite_prefs` / `user_remix_prefs`. Rewrite requires a nonblank
/// prompt. Remix accepts an empty prompt and uses its worker default.
public struct AIJobPrefs: Sendable, Hashable {
    public let provider: AIProvider
    public let model: String
    public let prompt: String

    public init(provider: AIProvider = .gemini, model: String = "", prompt: String = "") {
        self.provider = provider
        self.model = model
        self.prompt = prompt
    }

    /// The model actually sent: saved model, else the provider default (`rewrite_start` rejects blanks).
    public var effectiveModel: String {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return m.isEmpty ? provider.defaultModel : m
    }
}

public struct AIJobSnapshot: Sendable, Hashable {
    public let id: String
    public let status: AIJobStatus
    public let lastError: String?
    public let attempts: Int
    /// Raw `result_json` (remix: the produced `ParsedRecipeDraft`).
    public let resultJSON: Data?

    public init(id: String, status: AIJobStatus, lastError: String?, attempts: Int, resultJSON: Data?) {
        self.id = id
        self.status = status
        self.lastError = lastError
        self.attempts = attempts
        self.resultJSON = resultJSON
    }

    /// FAILED with `last_error = 'CANCELLED'` is a user cancel, not an error.
    public var wasCancelled: Bool { status == .failed && lastError == "CANCELLED" }

    /// Rewrite: instruction id → simplified steps (empty unless DONE).
    public var rewrittenSteps: [String: [SimplifiedStep]] {
        guard status == .done, let resultJSON else { return [:] }
        return RewriteResult.simplifiedSteps(from: resultJSON)
    }

    public var remixDraft: RemixDraft? {
        guard status == .done, let resultJSON else { return nil }
        return RemixDraft.decode(resultJSON)
    }

    public var multicookAIPlan: MulticookAIPlan? {
        guard status == .done, let resultJSON else { return nil }
        return try? JSONDecoder().decode(MulticookAIPlan.self, from: resultJSON)
    }
}

public enum AIJobError: Error, Sendable, LocalizedError, Equatable {
    /// `OCR_WORKER_NOT_CONFIGURED:` — the shared `import_worker_config` Vault secret is missing.
    case workerNotConfigured(String)
    case timedOut
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .workerNotConfigured(let msg): msg
        case .timedOut: "The AI job is still running. Check back in a minute."
        case .failed(let msg): msg
        }
    }
}

/// `rewrite_jobs.result_json` = `{ rewritten: [{ instructionId, simplifiedSteps }] }`.
/// `rewrite_complete` already patched these onto the server row; applying them
/// locally lets the UI preview/save without waiting for the next pull.
public enum RewriteResult {
    public static func simplifiedSteps(from data: Data) -> [String: [SimplifiedStep]] {
        guard let payload = LooseJSON.object(data) as? [String: Any],
              let entries = payload["rewritten"] as? [Any] else { return [:] }
        var result: [String: [SimplifiedStep]] = [:]
        for entry in entries {
            guard let row = entry as? [String: Any],
                  let id = row["instructionId"] as? String, !id.isEmpty,
                  let rawSteps = row["simplifiedSteps"] as? [Any] else { continue }
            let steps = rawSteps.compactMap { raw -> SimplifiedStep? in
                guard let step = raw as? [String: Any], let text = step["text"] as? String,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let duration = LooseJSON.double(step["durationSec"]).flatMap(Int.init(exactly:))
                    .flatMap { (1...CookingDurationParser.maximumSeconds).contains($0) ? $0 : nil }
                var temperature: Temperature?
                if let rawTemperature = step["temperature"] as? [String: Any],
                   let value = LooseJSON.double(rawTemperature["value"]),
                   let rawUnit = rawTemperature["unit"] as? String,
                   let unit = TemperatureUnit(rawValue: rawUnit) {
                    temperature = Temperature(value: value, unit: unit)
                }
                return SimplifiedStep(text: text, durationSec: duration, temperature: temperature, notes: step["notes"] as? String)
            }
            if !steps.isEmpty { result[id] = steps }
        }
        return result
    }

    /// New recipe with `simplifiedSteps` replaced on matching instructions.
    public static func apply(_ steps: [String: [SimplifiedStep]], to recipe: Recipe) -> Recipe {
        let instructions = recipe.instructions.map { step -> Instruction in
            guard let simplified = steps[step.id] else { return step }
            return Instruction(
                id: step.id,
                stepNumber: step.stepNumber,
                text: step.text,
                ingredientRefs: step.ingredientRefs,
                temperature: step.temperature,
                subInstructions: step.subInstructions,
                simplifiedSteps: simplified,
                notes: step.notes
            )
        }
        return Recipe(
            id: recipe.id,
            title: recipe.title,
            servings: recipe.servings,
            ingredients: recipe.ingredients,
            instructions: instructions,
            notes: recipe.notes,
            parentRecipeId: recipe.parentRecipeId,
            description: recipe.description,
            timeEstimate: recipe.timeEstimate,
            equipment: recipe.equipment,
            bookTitle: recipe.bookTitle,
            pageNumbers: recipe.pageNumbers,
            sourceImageText: recipe.sourceImageText,
            sourceUrl: recipe.sourceUrl,
            starred: recipe.starred,
            coverImagePath: recipe.coverImagePath
        )
    }
}

/// Compact readable recipe sent as `input_recipe_json` (`recipeToRemixInput.ts`).
public struct RemixInput: Sendable, Hashable, Codable {
    public let title: String
    public let servings: String?
    public let ingredients: [String]
    public let instructions: [String]

    public init(title: String?, servings: Servings?, ingredients: [Ingredient], instructions: [Instruction]) {
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.title = t.isEmpty ? "Untitled" : t
        self.servings = servings?.formatted
        self.ingredients = ingredients.map(RemixInput.line(for:))
        self.instructions = instructions.map(\.text)
    }

    public init(recipe: Recipe) {
        self.init(title: recipe.title, servings: recipe.servings, ingredients: recipe.ingredients, instructions: recipe.instructions)
    }

    public init(draft: RemixDraft) {
        self.init(title: draft.title, servings: draft.servings, ingredients: draft.ingredients, instructions: draft.instructions)
    }

    public static func line(for ing: Ingredient) -> String {
        let prep = ing.preparation.map { ", \($0)" } ?? ""
        if ing.isMeasured, let q = ing.quantity {
            return "\(q.formatted) \(ing.name)\(prep)".trimmingCharacters(in: .whitespaces)
        }
        let desc = ing.description.map { " (\($0))" } ?? ""
        return "\(ing.name)\(desc)\(prep)".trimmingCharacters(in: .whitespaces)
    }

    var jsonObject: [String: Any] {
        var obj: [String: Any] = ["title": title, "ingredients": ingredients, "instructions": instructions]
        if let servings { obj["servings"] = servings }
        return obj
    }
}

/// The worker's `ParsedRecipeDraft` (domain-shaped ingredients / instructions).
public struct RemixDraft: Sendable, Hashable {
    public let title: String?
    public let servings: Servings?
    public let ingredients: [Ingredient]
    public let instructions: [Instruction]
    public let description: String?
    public let timeEstimate: String?
    public let equipment: [String]?

    public init(
        title: String?,
        servings: Servings?,
        ingredients: [Ingredient],
        instructions: [Instruction],
        description: String? = nil,
        timeEstimate: String? = nil,
        equipment: [String]? = nil
    ) {
        self.title = title
        self.servings = servings
        self.ingredients = ingredients
        self.instructions = instructions
        self.description = description
        self.timeEstimate = timeEstimate
        self.equipment = equipment
    }

    private struct Wire: Decodable {
        let title: String?
        let servings: Servings?
        let ingredients: [Ingredient]?
        let instructions: [Instruction]?
        let description: String?
        let timeEstimate: String?
        let equipment: [String]?

        enum CodingKeys: String, CodingKey {
            case title, servings, ingredients, instructions, description, timeEstimate, equipment
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            title = try? c.decodeIfPresent(String.self, forKey: .title)
            servings = (try? c.decodeIfPresent(Servings.self, forKey: .servings)).flatMap { s in
                s.amount.isFinite && s.amount > 0 ? s : nil
            }
            ingredients = try? c.decodeIfPresent([Ingredient].self, forKey: .ingredients)
            instructions = try? c.decodeIfPresent([Instruction].self, forKey: .instructions)
            description = try? c.decodeIfPresent(String.self, forKey: .description)
            timeEstimate = try? c.decodeIfPresent(String.self, forKey: .timeEstimate)
            equipment = try? c.decodeIfPresent([String].self, forKey: .equipment)
        }
    }

    public static func decode(_ data: Data) -> RemixDraft? {
        guard let w = try? JSONDecoder().decode(Wire.self, from: data),
              let ingredients = w.ingredients,
              let instructions = w.instructions,
              !ingredients.isEmpty || !instructions.isEmpty || w.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        else { return nil }
        return RemixDraft(
            title: w.title,
            servings: w.servings,
            ingredients: ingredients,
            instructions: instructions,
            description: w.description.flatMap { $0.isEmpty ? nil : $0 },
            timeEstimate: w.timeEstimate.flatMap { $0.isEmpty ? nil : $0 },
            equipment: w.equipment.flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    /// Promote into a brand-new recipe (`buildRecipeFromDraft`): fresh ids with
    /// remapped step→ingredient refs, steps renumbered 1…n.
    public func toRecipe(parentRecipeId: String?, notes: String?) -> Recipe {
        var idMap: [String: String] = [:]
        let newIngredients: [Ingredient] = ingredients.map { ing in
            let newId = UUID().uuidString.lowercased()
            idMap[ing.id] = newId
            return Ingredient(
                id: newId,
                type: ing.type,
                name: ing.name,
                quantity: ing.quantity,
                preparation: ing.preparation,
                notes: ing.notes,
                description: ing.description
            )
        }
        let newInstructions: [Instruction] = instructions.enumerated().map { idx, step in
            Instruction(
                stepNumber: idx + 1,
                text: step.text,
                ingredientRefs: step.ingredientRefs.compactMap { ref in
                    idMap[ref.ingredientId].map { IngredientRef(ingredientId: $0, quantity: ref.quantity) }
                },
                temperature: step.temperature,
                subInstructions: step.subInstructions,
                simplifiedSteps: step.simplifiedSteps,
                notes: step.notes
            )
        }
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Recipe(
            title: t.isEmpty ? "Untitled remix" : t,
            servings: servings,
            ingredients: newIngredients,
            instructions: newInstructions,
            notes: notes,
            parentRecipeId: parentRecipeId,
            description: description,
            timeEstimate: timeEstimate,
            equipment: equipment
        )
    }
}

extension SupabaseClient {
    /// The user's saved provider/model/prompt for a job kind (nil when unset).
    public func fetchAIJobPrefs(_ kind: AIJobKind) async throws -> AIJobPrefs? {
        let data = try await restSelect(table: kind.prefsTable, queryItems: [
            URLQueryItem(name: "select", value: "provider,model,prompt"),
            URLQueryItem(name: "limit", value: "1"),
        ])
        guard let row = (LooseJSON.object(data) as? [[String: Any]])?.first else { return nil }
        return AIJobPrefs(
            provider: AIProvider(rawValue: LooseJSON.string(row["provider"]) ?? "") ?? .gemini,
            model: LooseJSON.string(row["model"]) ?? "",
            prompt: LooseJSON.string(row["prompt"]) ?? ""
        )
    }

    // Keep in sync with DEFAULT_REWRITE_PROMPT in apps/web/src/settings/rewriteSettings.ts.
    private static let defaultRewritePrompt = """
    You are a cooking assistant. You will receive a JSON object describing a recipe's instructions. For each instruction, break compound sentences into atomic single-action steps suitable for hands-free Cook Mode display.

    Return ONLY valid JSON (no markdown, no commentary) with this exact shape:

    {
      "rewritten": [
        {
          "instructionId": "<echo the input id verbatim>",
          "simplifiedSteps": [
            {
              "text": "<one action>",
              "durationSec": <integer or null>,
              "temperature": { "value": <number>, "unit": "FAHRENHEIT" | "CELSIUS" } | null,
              "notes": "<short hint>" | null
            }
          ]
        }
      ]
    }

    Rules:
    - One step per atomic action: one verb + one object, plus optional duration.
    - If the source mentions a duration ("for 2 minutes", "about 30 seconds"), extract it as integer seconds in durationSec ("2 minutes" -> 120, "30 seconds" -> 30). If no duration is mentioned, omit the field or use null.
    - If the source mentions a temperature ("over medium-high heat", "350F"), keep it on the relevant step.
    - Echo each input instructionId verbatim so we can match results back to the source steps.
    - Do not invent new instructions; only rephrase what is present.
    - Do not include the original sentence as a step — only the atomic rewrites.
    - No markdown, no code fences, JSON only.

    Example input:
    {
      "instructions": [
        {
          "id": "abc",
          "stepNumber": 1,
          "text": "Heat a large frying pan over medium-high heat, add the cumin and coriander seeds and toast for about 2 minutes, shaking the pan."
        }
      ]
    }

    Example output:
    {
      "rewritten": [
        {
          "instructionId": "abc",
          "simplifiedSteps": [
            { "text": "Heat a large frying pan over medium-high heat" },
            { "text": "Add the cumin and coriander seeds to the pan" },
            { "text": "Toast the seeds, shaking the pan", "durationSec": 120 }
          ]
        }
      ]
    }
    """

    /// `rewrite_start(p_recipe_id, p_provider, p_model, p_prompt)` → job id.
    public func startRewrite(recipeId: String, prefs: AIJobPrefs) async throws -> String {
        let body = try LooseJSON.encode([
            "p_recipe_id": recipeId,
            "p_provider": prefs.provider.rawValue,
            "p_model": prefs.effectiveModel,
            "p_prompt": prefs.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.defaultRewritePrompt : prefs.prompt,
        ])
        return try Self.decodeJobId(try await rpc("rewrite_start", jsonBody: body))
    }

    /// `remix_start(…, p_instruction, p_input_recipe_json)` → job id.
    public func startRemix(recipeId: String, instruction: String, input: RemixInput, prefs: AIJobPrefs) async throws -> String {
        let body = try LooseJSON.encode([
            "p_recipe_id": recipeId,
            "p_provider": prefs.provider.rawValue,
            "p_model": prefs.effectiveModel,
            "p_prompt": prefs.prompt,
            "p_instruction": instruction,
            "p_input_recipe_json": input.jsonObject,
        ] as [String: Any])
        return try Self.decodeJobId(try await rpc("remix_start", jsonBody: body))
    }

    /// Best-effort worker wake-up (`rewrite_kick` / `remix_kick`). Throws
    /// `AIJobError.workerNotConfigured` for the missing-Vault-secret case only.
    public func kickAIJob(_ kind: AIJobKind, recipeId: String?) async throws {
        var payload: [String: Any] = [:]
        if let recipeId { payload["p_recipe_id"] = recipeId }
        do {
            _ = try await rpc("\(kind.rawValue)_kick", jsonBody: LooseJSON.encode(payload))
        } catch SupabaseError.httpError(_, let message) where message.contains("OCR_WORKER_NOT_CONFIGURED") {
            throw AIJobError.workerNotConfigured(Self.postgrestMessage(message))
        }
    }

    public func cancelAIJob(_ kind: AIJobKind, jobId: String) async throws {
        _ = try await rpc("\(kind.rawValue)_cancel", jsonBody: LooseJSON.encode(["p_job_id": jobId]))
    }

    public func fetchAIJob(_ kind: AIJobKind, jobId: String) async throws -> AIJobSnapshot? {
        let select = "id,status,last_error,attempts,result_json"
        let data = try await restSelect(table: kind.table, queryItems: [
            URLQueryItem(name: "select", value: select),
            URLQueryItem(name: "id", value: "eq.\(jobId)"),
            URLQueryItem(name: "limit", value: "1"),
        ])
        guard let row = (LooseJSON.object(data) as? [[String: Any]])?.first else { return nil }
        return Self.jobSnapshot(from: row)
    }

    /// Latest job for a recipe (to resume a spinner after re-opening the screen).
    public func fetchLatestAIJob(_ kind: AIJobKind, recipeId: String) async throws -> AIJobSnapshot? {
        let select = "id,status,last_error,attempts,result_json"
        let data = try await restSelect(table: kind.table, queryItems: [
            URLQueryItem(name: "select", value: select),
            URLQueryItem(name: "recipe_id", value: "eq.\(recipeId)"),
            URLQueryItem(name: "order", value: "created_at.desc"),
            URLQueryItem(name: "limit", value: "1"),
        ])
        guard let row = (LooseJSON.object(data) as? [[String: Any]])?.first else { return nil }
        return Self.jobSnapshot(from: row)
    }

    /// Poll a job (1s by default, like the web hooks) until DONE/FAILED.
    public func waitForAIJob(
        _ kind: AIJobKind,
        jobId: String,
        pollInterval: Duration = .seconds(1),
        timeout: Duration = .seconds(300)
    ) async throws -> AIJobSnapshot {
        try await withThrowingTaskGroup(of: AIJobSnapshot.self) { group in
            group.addTask {
                while true {
                    try Task.checkCancellation()
                    guard let snapshot = try await self.fetchAIJob(kind, jobId: jobId) else {
                        throw AIJobError.failed("This AI job is no longer available.")
                    }
                    if snapshot.status.isTerminal { return snapshot }
                    try await Task.sleep(for: max(pollInterval, .milliseconds(10)))
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw AIJobError.timedOut
            }
            defer { group.cancelAll() }
            guard let snapshot = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return snapshot
        }
    }

    // MARK: - Multicook AI Plan Jobs

    public func startMulticookPlan(
        sessionId: String,
        userNote: String = "",
        fingerprint: String,
        payloadData: Data,
        prefs: AIJobPrefs
    ) async throws -> String {
        let payloadObj = (try? JSONSerialization.jsonObject(with: payloadData)) ?? [:]
        let body = try LooseJSON.encode([
            "p_session_id": sessionId,
            "p_provider": prefs.provider.rawValue,
            "p_model": prefs.effectiveModel,
            // Always use the server's Multicook prompt rather than any saved rewrite prompt.
            "p_prompt": "",
            "p_user_note": userNote,
            "p_fingerprint": fingerprint,
            "p_input_payload_json": payloadObj,
        ] as [String: Any])
        return try Self.decodeJobId(try await rpc("multicook_plan_start", jsonBody: body))
    }

    public func kickMulticookPlan(sessionId: String?) async throws {
        var payload: [String: Any] = [:]
        if let sessionId { payload["p_session_id"] = sessionId }
        do {
            _ = try await rpc("multicook_plan_kick", jsonBody: LooseJSON.encode(payload))
        } catch SupabaseError.httpError(_, let message) where message.contains("OCR_WORKER_NOT_CONFIGURED") {
            throw AIJobError.workerNotConfigured(Self.postgrestMessage(message))
        }
    }

    public func cancelMulticookPlan(jobId: String) async throws {
        _ = try await rpc("multicook_plan_cancel", jsonBody: LooseJSON.encode(["p_job_id": jobId]))
    }

    public func fetchMulticookPlanJob(jobId: String) async throws -> AIJobSnapshot? {
        let select = "id,status,last_error,attempts,result_json"
        let data = try await restSelect(table: "multicook_plan_jobs", queryItems: [
            URLQueryItem(name: "select", value: select),
            URLQueryItem(name: "id", value: "eq.\(jobId)"),
            URLQueryItem(name: "limit", value: "1"),
        ])
        guard let row = (LooseJSON.object(data) as? [[String: Any]])?.first else { return nil }
        return Self.jobSnapshot(from: row)
    }

    public func waitForMulticookPlanJob(
        jobId: String,
        pollInterval: Duration = .seconds(1),
        timeout: Duration = .seconds(300)
    ) async throws -> AIJobSnapshot {
        try await withThrowingTaskGroup(of: AIJobSnapshot.self) { group in
            group.addTask {
                while true {
                    try Task.checkCancellation()
                    guard let snapshot = try await self.fetchMulticookPlanJob(jobId: jobId) else {
                        throw AIJobError.failed("This Multicook AI plan job is no longer available.")
                    }
                    if snapshot.status.isTerminal { return snapshot }
                    try await Task.sleep(for: max(pollInterval, .milliseconds(10)))
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw AIJobError.timedOut
            }
            defer { group.cancelAll() }
            guard let snapshot = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return snapshot
        }
    }

    static func jobSnapshot(from row: [String: Any]) -> AIJobSnapshot? {
        guard let id = LooseJSON.string(row["id"]) else { return nil }
        var result: Data?
        if let r = row["result_json"], !(r is NSNull) {
            if let s = r as? String {
                result = Data(s.utf8)
            } else {
                result = try? JSONSerialization.data(withJSONObject: r, options: [.fragmentsAllowed])
            }
        }
        return AIJobSnapshot(
            id: id,
            status: AIJobStatus(rawValue: LooseJSON.string(row["status"]) ?? "") ?? .pending,
            lastError: LooseJSON.string(row["last_error"]),
            attempts: LooseJSON.double(row["attempts"]).flatMap(Int.init(exactly:)) ?? 0,
            resultJSON: result
        )
    }

    static func decodeJobId(_ data: Data) throws -> String {
        if let s = LooseJSON.object(data) as? String, !s.isEmpty { return s }
        throw SupabaseError.invalidResponse("job id missing from RPC response")
    }

    /// Extracts `message` from a PostgREST error body (falls back to the raw text).
    static func postgrestMessage(_ raw: String) -> String {
        if let obj = LooseJSON.object(Data(raw.utf8)) as? [String: Any], let msg = obj["message"] as? String {
            return msg
        }
        return raw
    }
}

// MARK: - Storage: recipe covers + cooking photos

public enum StorageBuckets {
    public static let covers = "covers"
    public static let cookingPhotos = "cooking-photos"
}

extension SupabaseClient {
    /// Immutable 1-year cache + `coverObjectKey` + `thumbPath(for:)` live in `SupabaseClient+Discover.swift`.
    /// `storageRemove(bucket:paths:)` lives in `SupabaseClient+Import.swift`.

    /// Upload a (pre-downscaled) recipe cover to the public `covers` bucket under
    /// `<userId>/recipes/<recipeId>-<hash>.<ext>`; returns the path to store on the
    /// recipe. The previous path is retained because copies and devices can
    /// still reference it.
    public func uploadRecipeCover(
        recipeId: String,
        imageData: Data,
        contentType: String = "image/jpeg",
        fileExtension: String = "jpg",
        thumbnailData: Data? = nil,
        previousPath _: String? = nil
    ) async throws -> String {
        let userId = try requireUserId()
        let path = Self.coverObjectKey(prefix: "\(userId)/recipes", id: recipeId, bytes: imageData, ext: fileExtension)
        try await uploadObject(bucket: StorageBuckets.covers, path: path, data: imageData, contentType: contentType, cacheControl: Self.coverCacheControl)
        if let thumbnailData {
            // A missing thumb never fails the cover set.
            try? await uploadObject(bucket: StorageBuckets.covers, path: Self.thumbPath(for: path), data: thumbnailData, contentType: "image/jpeg", cacheControl: Self.coverCacheControl)
        }
        return path
    }

    /// Upload one cooking photo to `<ownerId>/<eventId>/<uuid>.jpg` in `cooking-photos`.
    public func uploadCookingPhoto(eventId: String, jpegData: Data) async throws -> String {
        let userId = try requireUserId()
        let path = "\(userId)/\(eventId)/\(UUID().uuidString.lowercased()).jpg"
        try await uploadObject(bucket: StorageBuckets.cookingPhotos, path: path, data: jpegData, contentType: "image/jpeg", cacheControl: nil)
        return path
    }

    public func deleteCookingPhotos(paths: [String], ownerId: String) async throws {
        guard !paths.isEmpty else { return }
        guard try requireUserId() == ownerId else { throw SupabaseError.unauthenticated }
        let ownedPaths = paths.filter { $0.hasPrefix(ownerId + "/") }
        guard !ownedPaths.isEmpty else { return }
        try await storageRemove(bucket: StorageBuckets.cookingPhotos, paths: ownedPaths)
    }

    public func cookingPhotoURL(path: String, expiresIn: Int = 3600) async throws -> URL {
        try await storageSignedURL(bucket: StorageBuckets.cookingPhotos, path: path, expiresIn: expiresIn)
    }

    func uploadObject(bucket: String, path: String, data: Data, contentType: String, cacheControl: String?) async throws {
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let url = config.url.appendingPathComponent("storage/v1/object/\(bucket)/\(clean)")
        var headers = ["Content-Type": contentType, "x-upsert": "true"]
        if let cacheControl { headers["cache-control"] = cacheControl }
        _ = try await send(method: "POST", url: url, extraHeaders: headers, body: data, requireAuth: true)
    }
}

// MARK: - Shopping list extras (`shopping_list_items`)

public struct ShoppingListExtraItem: Sendable, Hashable, Identifiable, Codable {
    public let id: String
    public var name: String
    public var quantityText: String?
    public var note: String?
    public var recipeId: String?
    public var checked: Bool
    public var createdAt: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        quantityText: String? = nil,
        note: String? = nil,
        recipeId: String? = nil,
        checked: Bool = false,
        createdAt: String? = nil
    ) {
        self.id = id
        self.name = name
        self.quantityText = quantityText
        self.note = note
        self.recipeId = recipeId
        self.checked = checked
        self.createdAt = createdAt
    }

    static func from(_ row: [String: Any]) -> ShoppingListExtraItem? {
        guard let id = LooseJSON.string(row["id"]), let name = LooseJSON.string(row["name"]) else { return nil }
        return ShoppingListExtraItem(
            id: id,
            name: name,
            quantityText: LooseJSON.string(row["quantity_text"]),
            note: LooseJSON.string(row["note"]),
            recipeId: LooseJSON.string(row["recipe_id"]),
            checked: (row["checked"] as? Bool) ?? false,
            createdAt: LooseJSON.string(row["created_at"])
        )
    }
}

extension SupabaseClient {
    public func listShoppingListItems(ownerId expectedOwner: String? = nil) async throws -> [ShoppingListExtraItem] {
        let ownerId = try requireUserId()
        guard expectedOwner == nil || expectedOwner == ownerId else { throw SupabaseError.unauthenticated }
        let pageSize = 500
        let filters = [
            URLQueryItem(name: "select", value: "id,name,quantity_text,note,recipe_id,checked,created_at"),
            URLQueryItem(name: "owner_id", value: "eq.\(ownerId)"),
            URLQueryItem(name: "order", value: "id.asc"),
            URLQueryItem(name: "limit", value: String(pageSize)),
        ]
        var result: [ShoppingListExtraItem] = []
        while true {
            try Task.checkCancellation()
            guard try requireUserId() == ownerId else { throw SupabaseError.unauthenticated }
            var pageFilters = filters
            if let last = result.last {
                pageFilters.append(URLQueryItem(name: "id", value: "gt.\(last.id)"))
            }
            let data = try await restSelect(table: "shopping_list_items", queryItems: pageFilters)
            guard try requireUserId() == ownerId else { throw SupabaseError.unauthenticated }
            guard let rows = LooseJSON.object(data) as? [[String: Any]] else {
                throw SupabaseError.invalidResponse("Invalid shopping list response")
            }
            let page = rows.compactMap(ShoppingListExtraItem.from)
            guard page.count == rows.count else {
                throw SupabaseError.invalidResponse("Invalid shopping list item")
            }
            if let last = result.last, let first = page.first, first.id <= last.id {
                throw SupabaseError.invalidResponse("Shopping list page did not advance")
            }
            result += page
            if page.count < pageSize { break }
        }
        return result.sorted { left, right in
            if left.checked != right.checked { return !left.checked }
            if left.createdAt != right.createdAt { return (left.createdAt ?? "") > (right.createdAt ?? "") }
            return left.id < right.id
        }
    }

    @discardableResult
    public func addShoppingListItem(name: String, quantityText: String?) async throws -> ShoppingListExtraItem? {
        let ownerId = try requireUserId()
        var row: [String: Any] = ["owner_id": ownerId, "name": name]
        let q = quantityText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        row["quantity_text"] = q.isEmpty ? NSNull() : q
        let data = try await restInsert(table: "shopping_list_items", jsonBody: LooseJSON.encode(row))
        return ((LooseJSON.object(data) as? [[String: Any]]) ?? []).compactMap(ShoppingListExtraItem.from).first
    }

    /// Replay an offline insertion without duplicating it or overwriting a
    /// row that another client has edited since the first attempt succeeded.
    public func insertShoppingListItemIfMissing(_ item: ShoppingListExtraItem, ownerId: String) async throws {
        guard try requireUserId() == ownerId else { throw SupabaseError.unauthenticated }
        let url = Self.restURL(base: config.url, path: "rest/v1/shopping_list_items", queryItems: [
            URLQueryItem(name: "on_conflict", value: "id"),
        ])
        var row: [String: Any] = [
            "id": item.id, "owner_id": ownerId, "name": item.name, "checked": item.checked,
        ]
        row["quantity_text"] = item.quantityText
        row["note"] = item.note
        row["recipe_id"] = item.recipeId
        row["created_at"] = item.createdAt
        _ = try await send(
            method: "POST", url: url,
            extraHeaders: ["Prefer": "resolution=ignore-duplicates,return=minimal"],
            body: LooseJSON.encode(row), requireAuth: true
        )
        guard try requireUserId() == ownerId else { throw SupabaseError.unauthenticated }
    }

    public func setShoppingListItemChecked(id: String, checked: Bool, ownerId: String? = nil) async throws {
        let currentOwnerId = try requireUserId()
        guard ownerId == nil || currentOwnerId == ownerId else { throw SupabaseError.unauthenticated }
        let body: [String: Any] = ["checked": checked, "updated_at": ISO8601DateFormatter().string(from: Date())]
        try await restUpdate(
            table: "shopping_list_items",
            filterQuery: [
                URLQueryItem(name: "id", value: "eq.\(id)"),
                URLQueryItem(name: "owner_id", value: "eq.\(currentOwnerId)"),
            ],
            jsonBody: LooseJSON.encode(body)
        )
        guard try requireUserId() == currentOwnerId else { throw SupabaseError.unauthenticated }
    }

    public func deleteShoppingListItem(id: String, ownerId: String? = nil) async throws {
        let currentOwnerId = try requireUserId()
        guard ownerId == nil || currentOwnerId == ownerId else { throw SupabaseError.unauthenticated }
        try await restDelete(table: "shopping_list_items", filterQuery: [
            URLQueryItem(name: "id", value: "eq.\(id)"),
            URLQueryItem(name: "owner_id", value: "eq.\(currentOwnerId)"),
        ])
        guard try requireUserId() == currentOwnerId else { throw SupabaseError.unauthenticated }
    }

    public func deleteCheckedShoppingListItems() async throws {
        try await restDelete(table: "shopping_list_items", filterQuery: [URLQueryItem(name: "checked", value: "eq.true")])
    }
}

// MARK: - Share links (`share/shareUrl.ts`)

public enum RecipeShareLinks {
    /// The native app's origin is unshareable, so links use the canonical web origin.
    public static let canonicalOrigin = URL(string: "https://cookyourbooks.app")!

    /// Short link resolving via `/r/:recipeId` (owner, co-members, or anyone if public).
    public static func bareRecipeURL(recipeId: String, origin: URL = canonicalOrigin) -> URL {
        origin.appendingPathComponent("r").appendingPathComponent(recipeId)
    }

    public static func recipeURL(collectionId: String, recipeId: String, origin: URL = canonicalOrigin) -> URL {
        origin.appendingPathComponent("collections").appendingPathComponent(collectionId)
            .appendingPathComponent("recipes").appendingPathComponent(recipeId)
    }

    public static func collectionURL(collectionId: String, origin: URL = canonicalOrigin) -> URL {
        origin.appendingPathComponent("collections").appendingPathComponent(collectionId)
    }
}

// MARK: - Cook Mode duration detection

/// A duration mentioned in step text ("simmer for 15 minutes").
public struct DetectedDuration: Sendable, Hashable, Identifiable {
    public var id: String { "\(label)|\(seconds)" }
    /// The matched text, e.g. `"1 hr 30 min"`.
    public let label: String
    /// Timer length. For ranges ("10–12 minutes") this is the lower bound — check early.
    public let seconds: Int
    /// Upper bound for ranges.
    public let maxSeconds: Int?

    public init(label: String, seconds: Int, maxSeconds: Int? = nil) {
        self.label = label
        self.seconds = seconds
        self.maxSeconds = maxSeconds
    }
}

public enum CookingDurationParser {
    public static let maximumSeconds = 72 * 3600
    private static let numberWords: [String: Double] = [
        "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
        "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12,
        "fifteen": 15, "twenty": 20, "thirty": 30, "forty": 40, "forty-five": 45, "fifty": 50,
        "sixty": 60, "ninety": 90, "half": 0.5, "a half": 0.5, "half an": 0.5, "half a": 0.5,
        "a couple of": 2, "a couple": 2, "couple of": 2,
    ]

    private static let vulgar: [Character: Double] = [
        "½": 0.5, "¼": 0.25, "¾": 0.75, "⅓": 1.0 / 3.0, "⅔": 2.0 / 3.0,
    ]

    private static let numberPattern =
        #"(?:\d+(?:\.\d+)?\s*[½¼¾⅓⅔]|\d+\s+\d+/\d+|\d+/\d+|\d+(?:\.\d+)?|[½¼¾⅓⅔]|half an?|half a|a couple(?: of)?|couple of|forty-five|an?|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty|thirty|forty|fifty|sixty|ninety)"#

    private static let unitPattern = #"(hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)"#

    /// One quantity + unit, optionally a range: `10-12 minutes`, `1 to 2 hours`, `1½ hrs`, `1h`.
    /// Built per call: `NSRegularExpression` isn't `Sendable` on every SDK, so it
    /// can't be a Swift 6 static constant. Compiling it is cheap next to rendering.
    private static func makeSingleRegex() -> NSRegularExpression {
        let p = #"(?:(?<=\d[hm])|(?<![\w./-]))(\#(numberPattern))(?:\s*(?:-|–|—|to|or)\s*(\#(numberPattern)))?(?:\s*|-)(?:and\s+a\s+half\s+)?\#(unitPattern)(?:\s+and\s+a\s+half)?(?![a-z])"#
        return try! NSRegularExpression(pattern: p, options: [.caseInsensitive])
    }

    /// Parse every duration in `text`, merging "1 hour 30 minutes" style compounds.
    public static func parse(_ text: String) -> [DetectedDuration] {
        let ns = text as NSString
        struct Piece {
            var range: NSRange
            var lo: Double
            var hi: Double?
            var unitSeconds: Double
        }
        var pieces: [Piece] = []
        for m in makeSingleRegex().matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let whole = ns.substring(with: m.range).lowercased()
            let unitRaw = ns.substring(with: m.range(at: 3)).lowercased()
            // Bare single-letter units are only accepted glued to a digit ("1h30m", "90s"),
            // so "2 m" (metres?) or "for a s…" never match.
            if unitRaw.count == 1 {
                let before = m.range(at: 3).location - 1
                guard before >= 0, let scalar = UnicodeScalar(ns.character(at: before)),
                      CharacterSet.decimalDigits.contains(scalar)
                else { continue }
            }
            // "a"/"an" alone must be followed by a full unit word: "an hour", not "a m".
            guard let lo = number(ns.substring(with: m.range(at: 1))) else { continue }
            var hi: Double?
            if m.range(at: 2).location != NSNotFound {
                hi = number(ns.substring(with: m.range(at: 2)))
            }
            let half = whole.contains("and a half") ? 0.5 : 0
            let unitSeconds: Double = unitRaw.hasPrefix("h") ? 3600 : unitRaw.hasPrefix("m") ? 60 : 1
            pieces.append(Piece(range: m.range, lo: lo + half, hi: hi.map { $0 + half }, unitSeconds: unitSeconds))
        }

        var out: [DetectedDuration] = []
        var i = 0
        while i < pieces.count {
            var cur = pieces[i]
            var loSec = cur.lo * cur.unitSeconds
            var hiSec = cur.hi.map { $0 * cur.unitSeconds }
            // Merge a following smaller unit joined by whitespace / "and" / ",": "1 hr 30 min".
            while i + 1 < pieces.count {
                let next = pieces[i + 1]
                guard next.unitSeconds < cur.unitSeconds, cur.hi == nil, next.hi == nil else { break }
                let gapStart = cur.range.location + cur.range.length
                let gap = ns.substring(with: NSRange(location: gapStart, length: next.range.location - gapStart))
                    .trimmingCharacters(in: .whitespaces).lowercased()
                guard gap.isEmpty || gap == "and" || gap == "," else { break }
                loSec += next.lo * next.unitSeconds
                hiSec = nil
                cur = Piece(
                    range: NSRange(location: cur.range.location, length: next.range.location + next.range.length - cur.range.location),
                    lo: cur.lo, hi: nil, unitSeconds: next.unitSeconds
                )
                i += 1
            }
            if let seconds = Int(exactly: loSec.rounded()), (1...maximumSeconds).contains(seconds) {
                let label = ns.substring(with: cur.range).trimmingCharacters(in: .whitespaces)
                let maxS = hiSec.flatMap { Int(exactly: $0.rounded()) }.flatMap {
                    ($0 > seconds && $0 <= maximumSeconds) ? $0 : nil
                }
                out.append(DetectedDuration(label: label, seconds: seconds, maxSeconds: maxS))
            }
            i += 1
        }
        return out
    }

    /// Durations for a step: the structured `simplifiedSteps[].durationSec` first,
    /// then whatever the prose mentions — deduped by seconds.
    public static func durations(for step: Instruction) -> [DetectedDuration] {
        var out: [DetectedDuration] = []
        var seen: Set<Int> = []
        for sub in step.simplifiedSteps ?? [] {
            if let d = sub.durationSec, (1...maximumSeconds).contains(d), seen.insert(d).inserted {
                out.append(DetectedDuration(label: formatClock(d, style: .words), seconds: d))
            }
        }
        for text in [step.text] + (step.subInstructions ?? []) {
            for d in parse(text) where seen.insert(d.seconds).inserted {
                out.append(d)
            }
        }
        return out
    }

    public enum ClockStyle: Sendable { case digital, words }

    /// `"1:05:00"` / `"05:00"` (digital) or `"1 hr 5 min"` (words).
    public static func formatClock(_ seconds: Int, style: ClockStyle = .digital) -> String {
        let s = max(0, seconds)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        switch style {
        case .digital:
            return h > 0
                ? String(format: "%d:%02d:%02d", h, m, sec)
                : String(format: "%02d:%02d", m, sec)
        case .words:
            var parts: [String] = []
            if h > 0 { parts.append("\(h) hr") }
            if m > 0 { parts.append("\(m) min") }
            if sec > 0 || parts.isEmpty { parts.append("\(sec) sec") }
            return parts.joined(separator: " ")
        }
    }

    static func number(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if let w = numberWords[s] { return w }
        if let last = s.last, let frac = vulgar[last] {
            let head = s.dropLast().trimmingCharacters(in: .whitespaces)
            if head.isEmpty { return frac }
            return Double(head).map { $0 + frac }
        }
        let parts = s.split(whereSeparator: \.isWhitespace)
        if parts.count == 2, let whole = Double(parts[0]), let f = fraction(String(parts[1])) {
            return whole + f
        }
        if let f = fraction(s) { return f }
        return Double(s)
    }

    private static func fraction(_ s: String) -> Double? {
        let p = s.split(separator: "/")
        guard p.count == 2, let n = Double(p[0]), let d = Double(p[1]), d > 0 else { return nil }
        return n / d
    }
}
